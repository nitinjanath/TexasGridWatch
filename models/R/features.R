# Shared feature building and model definitions for the forecast and range scripts.
# Source from the repo root: source("models/R/features.R")

suppressPackageStartupMessages({
  library(dplyr); library(tidyr); library(readr)
  library(tidymodels); library(mgcv)
})
tidymodels_prefer()
source("models/R/db.R")

TRAIN_END <- as.Date("2023-12-31")
VALID_END <- as.Date("2024-12-31")

# Returns the modeling table (one row per day, all features known ~10:00 CT the day
# before) with a `split` column: train (to 2023), valid (2024), test (2025+).
load_features <- function() {
  con <- gw_connect()
  raw <- dbGetQuery(con, "select * from marts.fct_daily_features order by local_date")
  dbDisconnect(con)
  stopifnot(!anyDuplicated(raw$local_date), all(diff(raw$local_date) == 1))  # lags below assume one row per day

  temp_cols <- c("wx_temp_max_f", "wx_temp_min_f", "wx_temp_mean_f", "wx_temp_5pm_f", "wx_temp_7am_f",
                 grep("^wx_(abilene|austin|corpus|dallas|houston|midland|san_antonio|tyler|wichita_falls)_(max|min)_f$",
                      names(raw), value = TRUE))

  # Mean of x over the rows D-8 .. D-2 (needs at least 5 non-missing days).
  last_week_mean <- function(x) {
    vapply(seq_along(x), function(i) {
      j <- (i - 8):(i - 2)
      j <- j[j > 0]
      v <- x[j]
      if (sum(!is.na(v)) < 5) NA_real_ else mean(v, na.rm = TRUE)
    }, numeric(1))
  }

  d <- raw
  for (col in temp_cols) {
    wk <- last_week_mean(d[[col]])
    d[[paste0(col, "_wk")]]    <- wk
    d[[paste0(col, "_delta")]] <- d[[col]] - wk
  }

  features <- d |>
    mutate(
      level      = peak_mean_lag2_8_mw,          # last known week's average daily peak
      ratio      = peak_mw / level,              # target
      cdd        = pmax(wx_temp_mean_f - 65, 0), # cooling / heating degrees, statewide
      hdd        = pmax(65 - wx_temp_mean_f, 0),
      cdd_wk     = pmax(wx_temp_mean_f_wk - 65, 0),
      hdd_wk     = pmax(65 - wx_temp_mean_f_wk, 0),
      day_of_week = factor(day_of_week, levels = 1:7),
      is_holiday = as.integer(is_holiday),
      split = case_when(local_date <= TRAIN_END ~ "train",
                        local_date <= VALID_END ~ "valid",
                        TRUE ~ "test")
    ) |>
    filter(n_hours >= 23, has_weather_forecast, !is.na(level), !is.na(wx_temp_max_f_wk),
           local_date >= as.Date("2021-09-27"))

  predictors <- c(temp_cols, paste0(temp_cols, "_delta"),
                  "cdd", "hdd", "cdd_wk", "hdd_wk", "day_of_week", "is_holiday", "day_of_year")

  features
}

PREDICTORS_EXTRA <- c("cdd", "hdd", "cdd_wk", "hdd_wk", "day_of_week", "is_holiday", "day_of_year")
predictor_names <- function(features) {
  temp_cols <- grep("^wx_.*_f$", names(features), value = TRUE)
  temp_cols <- temp_cols[!grepl("_(wk|delta)$", temp_cols) & !grepl("apparent|dew", temp_cols)]
  c(temp_cols, paste0(temp_cols, "_delta"), PREDICTORS_EXTRA)
}

# Smooth curves for tomorrow's forecast high and low and last week's high and low:
# demand responds to the change, and to how extreme the level is (AC and heating
# both kick in nonlinearly). Cyclic spline for time of year; weekday and holiday shifts.
fit_gam <- function(df) {
  gam(ratio ~ s(wx_temp_max_f) + s(wx_temp_min_f) + s(wx_temp_max_f_wk) + s(wx_temp_min_f_wk) +
        s(day_of_year, bs = "cc", k = 12) + day_of_week + is_holiday,
      data = df, method = "REML", knots = list(day_of_year = c(0.5, 366.5)))
}

# xgboost workflow on the ratio target; pass tune() placeholders or fixed values.
xgb_workflow <- function(train, predictors, tree_depth = tune(), learn_rate = tune(),
                         min_n = tune(), mtry = tune(), sample_size = tune()) {
  rec <- recipe(ratio ~ ., data = train[, c("ratio", predictors)]) |>
    step_dummy(day_of_week, one_hot = TRUE) |>
    step_zv(all_predictors())
  # !! injects the values; parsnip otherwise records the argument names unevaluated.
  spec <- boost_tree(trees = 1000, tree_depth = !!tree_depth, learn_rate = !!learn_rate,
                     min_n = !!min_n, mtry = !!mtry, sample_size = !!sample_size, stop_iter = 50) |>
    set_engine("xgboost", nthread = 4) |>
    set_mode("regression")
  workflow(rec, spec)
}

# Tuned settings saved by 02_forecast_model.R.
saved_xgb_workflow <- function(train, predictors, path = "outputs/forecast/xgb_params.csv") {
  p <- read_csv(path, show_col_types = FALSE)
  xgb_workflow(train, predictors, tree_depth = p$tree_depth, learn_rate = p$learn_rate,
               min_n = p$min_n, mtry = p$mtry, sample_size = p$sample_size)
}

# GAM + xgboost average, back in MW.
predict_ensemble <- function(df, gam_model, xgb_model) {
  df |> mutate(
    gam        = as.numeric(predict(gam_model, newdata = df)) * level,
    xgboost    = predict(xgb_model, new_data = df)$.pred * level,
    grid_watch = (gam + xgboost) / 2
  )
}

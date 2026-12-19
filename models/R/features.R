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
TEST_END  <- as.Date("2025-12-31")   # 2026+ = second holdout (06_backtest_2026.R)

# Returns the modeling table (one row per day, all features known ~10:00 CT the day
# before) with a `split` column: train (to 2023), valid (2024), test (2025+).
#
# `raw` (optional) replaces marts.fct_daily_features with a table of the same columns,
# e.g. one whose wx_* columns hold observed weather (Uri backtest). `min_date` is the
# first day kept (the default is the first day with archived day-ahead weather and a
# full week of features).
load_features <- function(keep_dates = as.Date(character()), raw = NULL,
                          min_date = as.Date("2021-09-27")) {
  if (is.null(raw)) {
    con <- gw_connect()
    raw <- dbGetQuery(con, "select * from marts.fct_daily_features order by local_date")
    dbDisconnect(con)
  }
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
                        local_date <= TEST_END  ~ "test",
                        TRUE ~ "holdout_2026")
    ) |>
    # Rows with a complete actual, plus requested future dates (no actual yet).
    filter(n_hours >= 23 | local_date %in% keep_dates,
           has_weather_forecast, !is.na(level), !is.na(wx_temp_max_f_wk),
           local_date >= min_date)

  predictors <- c(temp_cols, paste0(temp_cols, "_delta"),
                  "cdd", "hdd", "cdd_wk", "hdd_wk", "day_of_week", "is_holiday", "day_of_year")

  stopifnot(all(features$local_date[features$split == "test"] <= TEST_END))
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

# ---- 80% ranges: adaptive conformal walk ------------------------------------------
RANGE_ALPHA <- 0.20   # 80% range: 10% allowed below, 10% above
RANGE_GAMMA <- 0.01   # adaptive step size

# Walks forward through `df` (local_date, grid_watch, size, peak_mw; peak_mw may be NA
# for days not yet known) and sets lo/hi for every row. Before forecasting date t it
# learns from every day up to t-2 (the outcomes known at issue time): their scores
# join the pool, and each miss above/below nudges that side's quantile level.
# Returns the rows with lo/hi plus the final state.
aci_walk <- function(df, pool, a_lo = RANGE_ALPHA / 2, a_hi = RANGE_ALPHA / 2,
                     alpha = RANGE_ALPHA, gamma = RANGE_GAMMA) {
  df <- arrange(df, local_date)
  df$lo <- NA_real_; df$hi <- NA_real_
  df$score <- (df$peak_mw / df$grid_watch - 1) / df$size
  applied <- rep(FALSE, nrow(df))
  clamp <- function(a) min(max(a, 0.001), 0.5)
  for (i in seq_len(nrow(df))) {
    ready <- which(!applied & df$local_date <= df$local_date[i] - 2 &
                     !is.na(df$peak_mw) & !is.na(df$lo))
    for (j in ready) {
      a_lo <- a_lo + gamma * (alpha / 2 - (df$peak_mw[j] < df$lo[j]))
      a_hi <- a_hi + gamma * (alpha / 2 - (df$peak_mw[j] > df$hi[j]))
      pool <- c(pool, df$score[j])
      applied[j] <- TRUE
    }
    df$lo[i] <- df$grid_watch[i] * (1 + df$size[i] * quantile(pool, clamp(a_lo), names = FALSE))
    df$hi[i] <- df$grid_watch[i] * (1 + df$size[i] * quantile(pool, 1 - clamp(a_hi), names = FALSE))
  }
  list(df = df, a_lo = a_lo, a_hi = a_hi, pool = pool)
}

# ---- Stress risk --------------------------------------------------------------------
# Daily rows with stress labels and the stress-model inputs, all known at issue time.
# Future dates (no price yet) are kept when listed in keep_dates.
stress_data <- function(keep_dates = as.Date(character()), raw = NULL, min_date = as.Date("2021-09-27")) {
  con <- gw_connect()
  prices <- dbGetQuery(con, "select local_date, is_stress, is_stress_1000, max_hourly_price_usd_mwh from marts.fct_daily_prices")
  peaks  <- dbGetQuery(con, "select local_date, peak_mw from marts.fct_daily_peak where n_hours >= 23 order by local_date")
  dbDisconnect(con)
  window_stat <- function(dates, x, at, from, to, f, min_n) {
    vapply(at, function(t) {
      v <- x[dates >= t - from & dates <= t - to]; v <- v[!is.na(v)]
      if (length(v) < min_n) NA_real_ else f(v)
    }, numeric(1))
  }
  base <- load_features(keep_dates = keep_dates, raw = raw, min_date = min_date) |>
    select(local_date, year, month, day_of_year, level, wx_temp_max_f, wx_temp_min_f, wx_temp_mean_f_delta) |>
    left_join(prices, by = "local_date")
  base |>
    mutate(record_365     = window_stat(peaks$local_date, peaks$peak_mw, local_date, 366, 2, max, 300),
           stress_rate_90 = window_stat(prices$local_date, as.numeric(prices$is_stress), local_date, 92, 2, mean, 60),
           near_record    = level / record_365,
           y     = as.integer(is_stress),
           y1000 = as.integer(is_stress_1000)) |>
    filter(!is.na(record_365), !is.na(stress_rate_90), !is.na(y) | local_date %in% keep_dates) |>
    arrange(local_date)
}

STRESS_F_WEATHER <- y ~ s(wx_temp_max_f, k = 5) + s(wx_temp_min_f, k = 5) + s(near_record, k = 4)
STRESS_F_REGIME  <- update(STRESS_F_WEATHER, . ~ . + s(stress_rate_90, k = 4))

stress_prob <- function(formula, train, test, outcome = "y") {
  formula <- update(formula, as.formula(paste(outcome, "~ .")))
  m <- gam(formula, data = train, family = binomial, method = "REML")
  as.numeric(predict(m, newdata = test, type = "response"))
}

risk_level <- function(p) case_when(is.na(p) ~ NA_character_, p < 0.05 ~ "Low",
                                    p < 0.20 ~ "Moderate", TRUE ~ "Elevated")

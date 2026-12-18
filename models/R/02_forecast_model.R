# Stage 3: day-ahead peak demand forecast.
#
# Run from the repo root:  Rscript models/R/02_forecast_model.R
#
# ---------------------------------------------------------------------------
# DESIGN NOTES (the "why" behind each choice, for the write-up and interviews)
#
# 1. Target = tomorrow's peak / the average daily peak of the last known week
#    (D-2 .. D-8), not raw MW.
#    ERCOT load grows every year. Tree models cannot predict outside the range they
#    were trained on, so a model trained on 2022-2023 MW under-forecasts 2025.
#    A first version divided by the trailing ONE-YEAR average instead; on a fast-
#    growing grid that average lags the real level by ~6 months and the model was
#    2.1x ERCOT's error. Last week's level is current, so the model only has to learn
#    "how different will tomorrow be from last week", which is mostly weather.
#
# 2. Weather enters twice: tomorrow's forecast AND how it differs from last week.
#    If last week averaged 95F and tomorrow is forecast at 105F, the change explains
#    most of the change in demand. Past days' values are the day-ahead forecasts that
#    were issued for them, so nothing observed leaks in.
#    Temperature only: Open-Meteo's archived day-ahead forecasts have no humidity,
#    wind, cloud or solar before 2024-01-20, so those are empty in every training year.
#
# 3. Only what is known ~10:00 Central the day before.
#    Demand through D-2 (D-1 is not finished at issue time). ERCOT's own forecast is
#    deliberately NOT a feature, so Grid Watch is an independent forecast and the
#    comparison with ERCOT is fair.
#
# 4. Ensemble = average of two different models.
#    - GAM (mgcv): smooth temperature curves; interpretable (the "temperature effect").
#    - Gradient-boosted trees (xgboost via tidymodels): interactions, city detail.
#    On 2024 validation: xgboost ~2,030 MW, GAM 2,131, average 1,964. Their errors are
#    partly independent, so averaging helps. Six variants were compared on 2024 in
#    total; the design was then frozen before 2025 was scored.
#
# 5. Time-ordered evaluation.
#    Train 2021-09 .. 2023-12. Validation 2024 (design choice). Test 2025, scored once
#    with models refit on train + validation. xgboost hyperparameters are tuned with
#    expanding-window CV inside the training years (never random folds).
# ---------------------------------------------------------------------------

suppressPackageStartupMessages({
  library(dplyr); library(tidyr); library(readr)
  library(tidymodels); library(mgcv)
})
tidymodels_prefer()
source("models/R/db.R")
set.seed(2026)

TRAIN_END  <- as.Date("2023-12-31")
VALID_END  <- as.Date("2024-12-31")
SCORE_TEST <- TRUE   # design frozen on 2024 validation before this was turned on

# ---- Data -------------------------------------------------------------------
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

train <- filter(features, split == "train")
valid <- filter(features, split == "valid")
test  <- filter(features, split == "test")
cat(sprintf("Days: train %d (%s..%s), valid %d, test %d\n",
            nrow(train), min(train$local_date), max(train$local_date), nrow(valid), nrow(test)))

# ---- Model A: GAM ------------------------------------------------------------
# Smooth curves for tomorrow's forecast high and low and last week's high and low:
# demand responds to the change, and to how extreme the level is (AC and heating
# both kick in nonlinearly). Cyclic spline for time of year; weekday and holiday shifts.
fit_gam <- function(df) {
  gam(ratio ~ s(wx_temp_max_f) + s(wx_temp_min_f) + s(wx_temp_max_f_wk) + s(wx_temp_min_f_wk) +
        s(day_of_year, bs = "cc", k = 12) + day_of_week + is_holiday,
      data = df, method = "REML", knots = list(day_of_year = c(0.5, 366.5)))
}
gam_fit <- fit_gam(train)

# ---- Model B: gradient-boosted trees, tuned with time-ordered CV --------------
rec <- recipe(ratio ~ ., data = train[, c("ratio", predictors)]) |>
  step_dummy(day_of_week, one_hot = TRUE) |>
  step_zv(all_predictors())

xgb_spec <- boost_tree(
  trees = 1000, tree_depth = tune(), learn_rate = tune(), min_n = tune(),
  mtry = tune(), sample_size = tune(), stop_iter = 50
) |>
  set_engine("xgboost", nthread = 4) |>
  set_mode("regression")
wf <- workflow(rec, xgb_spec)

# Expanding window: first 12 months train, next 3 assess, slide by 3 months.
folds <- sliding_period(train, index = local_date, period = "month",
                        lookback = Inf, assess_stop = 3, step = 3, skip = 11)
cat(sprintf("Tuning xgboost on %d time-ordered folds...\n", nrow(folds)))
grid <- grid_space_filling(
  tree_depth(c(2, 6)), learn_rate(c(-2.5, -1)), min_n(c(5, 40)),
  mtry(c(8L, 30L)), sample_prop(c(0.6, 1)), size = 25
)
tuned <- tune_grid(wf, resamples = folds, grid = grid, metrics = metric_set(mae))
best <- select_best(tuned, metric = "mae")
cat("Best xgboost settings (CV MAE on ratio):\n")
print(as.data.frame(best |> select(-.config)), row.names = FALSE)
xgb_wf <- finalize_workflow(wf, best)
xgb_fit <- fit(xgb_wf, data = train)

# ---- Predict and score -------------------------------------------------------
predict_all <- function(df, gam_model, xgb_model) {
  df |> mutate(
    gam                 = as.numeric(predict(gam_model, newdata = df)) * level,
    xgboost             = predict(xgb_model, new_data = df)$.pred * level,
    grid_watch          = (gam + xgboost) / 2,
    ercot               = ercot_forecast_peak_mw,
    same_hour_last_week = peak_lag7_mw
  )
}

FORECASTS <- c("grid_watch", "xgboost", "gam", "ercot", "same_hour_last_week")

score <- function(df, by = "day_type") {
  df |>
    group_by(year) |>
    mutate(day_type = if_else(peak_mw >= quantile(peak_mw, 0.95),
                              "extreme (top 5% of year)", "normal"),
           season = case_when(month %in% 6:9 ~ "summer (Jun-Sep)",
                              month %in% c(12, 1, 2) ~ "winter (Dec-Feb)",
                              TRUE ~ "shoulder")) |>
    ungroup() |>
    pivot_longer(all_of(FORECASTS), names_to = "forecast", values_to = "predicted") |>
    filter(!is.na(predicted)) |>
    mutate(error = predicted - peak_mw) |>
    group_by(across(all_of(by)), forecast) |>
    summarise(days = n(),
              mae_mw = round(mean(abs(error))),
              mape_pct = round(100 * mean(abs(error) / peak_mw), 2),
              bias_mw = round(mean(error)),
              worst_mw = round(max(abs(error))),
              .groups = "drop") |>
    arrange(across(all_of(by)), mae_mw)
}

report <- function(scored, label) {
  cat(sprintf("\n==== %s ====\n", label))
  o <- score(scored |> mutate(all = "all days"), by = "all")
  print(as.data.frame(o), row.names = FALSE)
  cat("\n"); print(as.data.frame(score(scored, "day_type")), row.names = FALSE)
  cat("\n"); print(as.data.frame(score(scored, "season")), row.names = FALSE)
  gw <- o$mae_mw[o$forecast == "grid_watch"]; er <- o$mae_mw[o$forecast == "ercot"]
  cat(sprintf("\nGrid Watch %d MW vs ERCOT %d MW -> ratio %.2f (plan goal <= 1.10)\n", gw, er, gw / er))
  invisible(o)
}

dir.create("outputs/forecast", recursive = TRUE, showWarnings = FALSE)

valid_scored <- predict_all(valid, gam_fit, xgb_fit)
report(valid_scored, "VALIDATION (2024)")
write_csv(bind_rows(score(valid_scored |> mutate(all = "all days"), "all") |> rename(group = all),
                    score(valid_scored, "day_type") |> rename(group = day_type),
                    score(valid_scored, "season") |> rename(group = season)),
          "outputs/forecast/validation_scores.csv")

# GAM temperature curves (effect on the ratio), for the write-up and dashboard.
pdf(NULL)
smooths <- plot(gam_fit, pages = 1, n = 100)
dev.off()
curves <- bind_rows(lapply(smooths[1:4], function(s) tibble(term = s$ylab, temp_f = s$x, effect = s$fit[, 1])))
write_csv(curves, "outputs/forecast/gam_temperature_curves.csv")

imp <- xgboost::xgb.importance(model = extract_fit_engine(xgb_fit))
cat("\nTop xgboost features (gain):\n")
print(head(as.data.frame(imp[, c("Feature", "Gain")]), 10), row.names = FALSE)
write_csv(as.data.frame(imp), "outputs/forecast/xgb_importance.csv")

# ---- Final test: refit on train + valid, score 2025 once ---------------------
if (SCORE_TEST) {
  trval <- bind_rows(train, valid)
  test_scored <- predict_all(test, fit_gam(trval), fit(xgb_wf, data = trval))
  report(test_scored, "TEST (2025), scored once")
  write_csv(bind_rows(score(test_scored |> mutate(all = "all days"), "all") |> rename(group = all),
                      score(test_scored, "day_type") |> rename(group = day_type),
                      score(test_scored, "season") |> rename(group = season)),
            "outputs/forecast/test_scores.csv")
  write_csv(test_scored |> select(local_date, peak_mw, all_of(FORECASTS)),
            "outputs/forecast/test_predictions.csv")
}

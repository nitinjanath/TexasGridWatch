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

source("models/R/features.R")
set.seed(2026)

SCORE_TEST <- TRUE   # design frozen on 2024 validation before this was turned on

# ---- Data -------------------------------------------------------------------
features <- load_features()
predictors <- predictor_names(features)

train <- filter(features, split == "train")
valid <- filter(features, split == "valid")
test  <- filter(features, split == "test")
cat(sprintf("Days: train %d (%s..%s), valid %d, test %d\n",
            nrow(train), min(train$local_date), max(train$local_date), nrow(valid), nrow(test)))

gam_fit <- fit_gam(train)

# ---- Model B: gradient-boosted trees, tuned with time-ordered CV --------------
wf <- xgb_workflow(train, predictors)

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
dir.create("outputs/forecast", recursive = TRUE, showWarnings = FALSE)
write_csv(best |> select(-.config), "outputs/forecast/xgb_params.csv")
xgb_fit <- fit(xgb_wf, data = train)

# ---- Predict and score -------------------------------------------------------
predict_all <- function(df, gam_model, xgb_model) {
  predict_ensemble(df, gam_model, xgb_model) |> mutate(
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

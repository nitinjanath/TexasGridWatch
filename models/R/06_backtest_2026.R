# Second holdout year: 2026, scored the way the live system runs.
#
# Run from the repo root (after 02 and 03):  Rscript models/R/06_backtest_2026.R
#
# The model design was frozen on 2024 validation and scored once on 2025. 2026 was
# never looked at. Here each quarter of 2026 is predicted by the frozen design refit
# on all earlier data (as live retraining would), and the adaptive 80% range keeps
# walking forward from where 2025 ended. This also brings the range state up to date
# for the first live forecast (07_forecast_tomorrow.R).

source("models/R/features.R")
set.seed(2026)

features   <- load_features()
predictors <- predictor_names(features)
holdout    <- filter(features, split == "holdout_2026")
stopifnot(nrow(holdout) > 0)

quarters <- seq(as.Date("2026-01-01"), max(holdout$local_date), by = "quarter")
pred <- bind_rows(lapply(quarters, function(q) {
  q_end   <- seq(q, by = "quarter", length.out = 2)[2] - 1
  fit_df  <- filter(features, local_date <= q - 2)  # fully known before the quarter's first forecast
  pred_df <- filter(holdout, local_date >= q, local_date <= q_end)
  g <- fit_gam(fit_df)
  x <- fit(saved_xgb_workflow(fit_df, predictors), data = fit_df)
  cat(sprintf("2026 quarter %s: fit on %d days, predict %d\n", q, nrow(fit_df), nrow(pred_df)))
  predict_ensemble(pred_df, g, x)
}))

# ---- Point forecast scores ----------------------------------------------------------
scored <- pred |>
  mutate(ercot = ercot_forecast_peak_mw, same_hour_last_week = peak_lag7_mw,
         day_type = if_else(peak_mw >= quantile(peak_mw, 0.95), "extreme (top 5% of year)", "normal"),
         season = case_when(month %in% 6:9 ~ "summer (Jun-Sep)",
                            month %in% c(12, 1, 2) ~ "winter (Dec-Feb)", TRUE ~ "shoulder"))
point_scores <- function(df, by) {
  df |>
    mutate(all = "all days") |>
    pivot_longer(c(grid_watch, ercot, same_hour_last_week), names_to = "forecast", values_to = "p") |>
    filter(!is.na(p)) |>
    group_by(group = .data[[by]], forecast) |>
    summarise(days = n(), mae_mw = round(mean(abs(p - peak_mw))),
              mape_pct = round(100 * mean(abs(p - peak_mw) / peak_mw), 2),
              bias_mw = round(mean(p - peak_mw)), .groups = "drop") |>
    arrange(group, mae_mw)
}
pt <- bind_rows(point_scores(scored, "all"), point_scores(scored, "day_type"), point_scores(scored, "season"))
cat(sprintf("\n==== 2026 HOLDOUT (%s..%s): daily peak ====\n", min(scored$local_date), max(scored$local_date)))
print(as.data.frame(pt), row.names = FALSE)
o <- filter(pt, group == "all days")
cat(sprintf("\nGrid Watch %d MW vs ERCOT %d MW -> ratio %.2f (plan goal <= 1.10)\n",
            o$mae_mw[o$forecast == "grid_watch"], o$mae_mw[o$forecast == "ercot"],
            o$mae_mw[o$forecast == "grid_watch"] / o$mae_mw[o$forecast == "ercot"]))

# ---- Adaptive ranges: continue the walk from 2025 into 2026 ---------------------------
size_model <- readRDS("outputs/state/size_model.rds")
size_of <- function(df) as.numeric(predict(size_model, newdata = mutate(df, temp_swing = abs(wx_temp_mean_f_delta)),
                                           type = "response"))
seq_2025 <- read_csv("outputs/ranges/test_ranges_2025.csv", show_col_types = FALSE) |>
  select(local_date, grid_watch, size, peak_mw)
seq_2026 <- scored |> mutate(size = size_of(scored)) |> select(local_date, grid_watch, size, peak_mw)
pool0 <- read_csv("outputs/ranges/calibration_scores_2024.csv", show_col_types = FALSE)$score
walk <- aci_walk(bind_rows(seq_2025, seq_2026), pool = pool0)
r26 <- walk$df |> filter(local_date >= as.Date("2026-01-01")) |>
  left_join(scored |> select(local_date, day_type, season), by = "local_date")
cov <- function(df, by) df |> mutate(all = "all days") |> group_by(group = .data[[by]]) |>
  summarise(days = n(), coverage_pct = round(100 * mean(peak_mw >= lo & peak_mw <= hi), 1),
            below_pct = round(100 * mean(peak_mw < lo), 1), above_pct = round(100 * mean(peak_mw > hi), 1),
            avg_width_mw = round(mean(hi - lo)), .groups = "drop")
rc <- bind_rows(cov(r26, "all"), cov(r26, "day_type"), cov(r26, "season"))
cat("\n==== 2026 HOLDOUT: adaptive 80% range (target 77-83%) ====\n")
print(as.data.frame(rc), row.names = FALSE)

dir.create("outputs/backtest_2026", recursive = TRUE, showWarnings = FALSE)
write_csv(pt, "outputs/backtest_2026/point_scores.csv")
write_csv(rc, "outputs/backtest_2026/range_coverage.csv")
write_csv(r26 |> left_join(scored |> select(local_date, ercot), by = "local_date") |>
            select(local_date, peak_mw, grid_watch, size, range_low_mw = lo, range_high_mw = hi, ercot),
          "outputs/backtest_2026/predictions.csv")

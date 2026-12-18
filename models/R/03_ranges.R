# Stage 3b: 80% prediction ranges for the day-ahead peak, checked on 2025.
#
# Run from the repo root, after 02_forecast_model.R:  Rscript models/R/03_ranges.R
#
# ---------------------------------------------------------------------------
# DESIGN NOTES
#
# Goal (from the plan): the 80% range should contain the actual peak 77-83% of the
# time, on normal AND extreme days separately.
#
# Ranges need honest errors: errors from days the model never saw. So we first make
# rolling-origin forecasts for 2023-2024: for each quarter, refit on everything before
# it and predict the quarter. Those are the "calibration" errors. (Caveat: the xgboost
# settings were tuned on CV folds that include 2023, a mild optimism for 2023 only.)
#
# Errors are relative (actual / forecast - 1), because a 3% miss is 1.5 GW at 50 GW
# and 2.4 GW at 80 GW.
#
# Three methods, each scored on 2025 (never used for anything else):
#   A. fixed    - the 10th and 90th percentile of all calibration errors, every day.
#                 The plan's "simple version".
#   B. scaled   - a GAM learns the typical error SIZE from time of year and how sharply
#                 temperature is changing (fit on 2023 errors). 2024 errors divided by
#                 that size give "scores"; their 10th/90th percentiles set the range
#                 (split conformal). Winter and weather swings get wider ranges.
#   C. adaptive - B, plus online adjustment (adaptive conformal inference): after a
#                 miss above, the upper quantile level is raised; after hits it relaxes.
#                 Same below. Only uses outcomes known at issue time (D-2 and earlier),
#                 and 2025 scores join the score pool as they become known.
# ---------------------------------------------------------------------------

source("models/R/features.R")
set.seed(2026)

ALPHA <- 0.20   # 80% range: 10% allowed below, 10% above
GAMMA <- 0.01   # adaptive step size

features   <- load_features()
predictors <- predictor_names(features)

# ---- 1. Rolling-origin calibration forecasts (2023-2024) ---------------------
quarters <- seq(as.Date("2023-01-01"), as.Date("2024-10-01"), by = "quarter")
calib <- bind_rows(lapply(quarters, function(q) {
  q_end <- seq(q, by = "quarter", length.out = 2)[2] - 1
  fit_df  <- filter(features, local_date < q)
  pred_df <- filter(features, local_date >= q, local_date <= q_end)
  g <- fit_gam(fit_df)
  x <- fit(saved_xgb_workflow(fit_df, predictors), data = fit_df)
  cat(sprintf("calibration quarter %s: fit on %d days, predict %d\n", q, nrow(fit_df), nrow(pred_df)))
  predict_ensemble(pred_df, g, x)
}))
calib <- calib |> mutate(rel_err = peak_mw / grid_watch - 1)
cat(sprintf("Calibration MAE %.0f MW over %d days\n", mean(abs(calib$peak_mw - calib$grid_watch)), nrow(calib)))

# ---- 2. Test forecasts from 02_forecast_model.R --------------------------------
test <- read_csv("outputs/forecast/test_predictions.csv", show_col_types = FALSE) |>
  select(local_date, grid_watch) |>
  inner_join(filter(features, split == "test") |> select(-any_of("grid_watch")), by = "local_date") |>
  arrange(local_date)
stopifnot(nrow(test) > 300)

# ---- 3. Error-size model (for B and C) ------------------------------------------
add_size_inputs <- function(df) df |> mutate(temp_swing = abs(wx_temp_mean_f_delta))
calib <- add_size_inputs(calib); test <- add_size_inputs(test)
calib_fit   <- filter(calib, local_date <  as.Date("2024-01-01"))   # learn error size on 2023
calib_score <- filter(calib, local_date >= as.Date("2024-01-01"))   # conformal scores on 2024
size_model <- gam(abs(rel_err) ~ s(day_of_year, bs = "cc", k = 8) + s(temp_swing, k = 5),
                  data = calib_fit, family = Gamma(link = "log"), method = "REML",
                  knots = list(day_of_year = c(0.5, 366.5)))
error_size <- function(df) as.numeric(predict(size_model, newdata = df, type = "response"))
calib_score <- calib_score |> mutate(size = error_size(calib_score), score = rel_err / size)
test <- test |> mutate(size = error_size(test))

# ---- 4. Ranges on 2025 -----------------------------------------------------------
# A. fixed
qa <- quantile(calib$rel_err, c(ALPHA / 2, 1 - ALPHA / 2))
test <- test |> mutate(a_lo = grid_watch * (1 + qa[1]), a_hi = grid_watch * (1 + qa[2]))

# B. scaled split conformal
qb <- quantile(calib_score$score, c(ALPHA / 2, 1 - ALPHA / 2))
test <- test |> mutate(b_lo = grid_watch * (1 + size * qb[1]), b_hi = grid_watch * (1 + size * qb[2]))

# C. adaptive: walk forward through 2025 one day at a time.
pool <- calib_score$score
a_lo <- ALPHA / 2; a_hi <- ALPHA / 2
test$c_lo <- NA_real_; test$c_hi <- NA_real_
test$score <- (test$peak_mw / test$grid_watch - 1) / test$size
for (i in seq_len(nrow(test))) {
  # outcomes known at issue time: days up to D-2
  known <- which(test$local_date <= test$local_date[i] - 2)
  scores_now <- c(pool, test$score[known])
  lo_q <- quantile(scores_now, min(max(a_lo, 0.001), 0.5))
  hi_q <- quantile(scores_now, 1 - min(max(a_hi, 0.001), 0.5))
  test$c_lo[i] <- test$grid_watch[i] * (1 + test$size[i] * lo_q)
  test$c_hi[i] <- test$grid_watch[i] * (1 + test$size[i] * hi_q)
  # Update with the day that just became known (D-2 relative to the next forecast).
  j <- which(test$local_date == test$local_date[i] - 1)
  if (length(j) == 1 && !is.na(test$c_lo[j])) {
    a_lo <- a_lo + GAMMA * (ALPHA / 2 - (test$peak_mw[j] < test$c_lo[j]))
    a_hi <- a_hi + GAMMA * (ALPHA / 2 - (test$peak_mw[j] > test$c_hi[j]))
  }
}

# ---- 5. Score ------------------------------------------------------------------
long <- test |>
  group_by(year) |>
  mutate(day_type = if_else(peak_mw >= quantile(peak_mw, 0.95), "extreme (top 5% of year)", "normal")) |>
  ungroup() |>
  mutate(season = case_when(month %in% 6:9 ~ "summer (Jun-Sep)",
                            month %in% c(12, 1, 2) ~ "winter (Dec-Feb)",
                            TRUE ~ "shoulder")) |>
  pivot_longer(c(a_lo, a_hi, b_lo, b_hi, c_lo, c_hi), names_to = c("method", ".value"), names_sep = "_") |>
  mutate(method = recode(method, a = "A fixed", b = "B scaled conformal", c = "C adaptive"))

coverage <- function(df, by) {
  df |>
    group_by(across(all_of(by)), method) |>
    summarise(days = n(),
              coverage_pct = round(100 * mean(peak_mw >= lo & peak_mw <= hi), 1),
              below_pct = round(100 * mean(peak_mw < lo), 1),
              above_pct = round(100 * mean(peak_mw > hi), 1),
              avg_width_mw = round(mean(hi - lo)),
              .groups = "drop")
}

tables <- list(
  all      = coverage(long |> mutate(group = "all days"), "group"),
  day_type = coverage(long, "day_type") |> rename(group = day_type),
  season   = coverage(long, "season") |> rename(group = season)
)
cat("\n==== 80% RANGES ON 2025 (target coverage 77-83%) ====\n")
for (t in tables) { print(as.data.frame(t), row.names = FALSE); cat("\n") }

# How much can a coverage number move by chance? 95% binomial band at 80%:
for (n in c(19, 345, 364)) cat(sprintf("  n=%d days: coverage within %.0f%%..%.0f%% by chance alone\n",
                                       n, 100 * qbinom(0.025, n, 0.8) / n, 100 * qbinom(0.975, n, 0.8) / n))

dir.create("outputs/ranges", recursive = TRUE, showWarnings = FALSE)
write_csv(calib |> select(local_date, peak_mw, grid_watch, gam, xgboost),
          "outputs/ranges/calibration_forecasts_2023_2024.csv")
write_csv(bind_rows(tables), "outputs/ranges/coverage_2025.csv")
write_csv(test |> select(local_date, peak_mw, grid_watch, a_lo, a_hi, b_lo, b_hi, c_lo, c_hi),
          "outputs/ranges/test_ranges_2025.csv")

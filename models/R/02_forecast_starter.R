# Stage 3 starter: day-ahead peak demand forecast.
#
# This file loads the feature table, splits it by date, and scores predictions the
# same way 01_baselines.R does, so every number is comparable. The model itself is
# yours to write (see the TODO). The placeholder below just repeats last week's
# peak so the script runs end to end.
#
# Run from the repo root:  Rscript models/R/02_forecast_starter.R

suppressPackageStartupMessages({ library(dplyr); library(readr) })
source("models/R/db.R")

# ---- Data -------------------------------------------------------------------
# marts.fct_daily_features: one row per Central local date. Every feature is known by
# ~10:00 Central the day before (day1 weather forecasts, demand through D-2, calendar).
# See dbt/models/marts/fct_daily_features.sql for the definitions.
con <- gw_connect()
features <- dbGetQuery(con, "select * from marts.fct_daily_features order by local_date")
dbDisconnect(con)

features <- features |>
  filter(n_hours >= 23,               # drop the partial first/last day
         !is.na(peak_lag7_mw))        # first week has no lag features

# Days with no day-ahead weather forecast (Open-Meteo gap, 2023-12-30 to 2024-01-19).
# They are dropped here. Decide how you want to handle them and say so in the write-up.
message(sprintf("Dropping %d days without a weather forecast", sum(!features$has_weather_forecast)))
features <- filter(features, has_weather_forecast)

# ---- Split by date, never at random -----------------------------------------
# Train on earlier years, tune on a later one, and touch the test year once at the end.
# You may want a rolling-origin scheme instead. These dates are a starting point.
TRAIN_END <- as.Date("2023-12-31")
VALID_END <- as.Date("2024-12-31")   # validation: 2024, for tuning and model choice
                                      # test: 2025 onward, scored once at the end
SCORE_TEST <- FALSE                   # flip to TRUE only for the final run

features <- features |>
  mutate(split = case_when(local_date <= TRAIN_END ~ "train",
                           local_date <= VALID_END ~ "valid",
                           TRUE ~ "test"))
train <- filter(features, split == "train")
valid <- filter(features, split == "valid")
test  <- filter(features, split == "test")
message(sprintf("train %d days, valid %d, test %d", nrow(train), nrow(valid), nrow(test)))

# ---- Model -------------------------------------------------------------------
# TODO(you): fit the day-ahead model on `train`, tune on `valid`.
# Plan: gradient-boosted trees with tidymodels (+ a GAM for the temperature effect).
# Whether to use ercot_forecast_peak_mw as a feature is your call: with it, the model
# becomes "ERCOT + a correction" and is no longer an independent forecast.
#
# predict_peak() must return one predicted peak (MW) per row of `newdata`.
predict_peak <- function(newdata) {
  newdata$peak_lag7_mw  # PLACEHOLDER: same day last week. Replace with your model.
}

# ---- Score -------------------------------------------------------------------
# Same metrics and the same "extreme = top 5% of the year" definition as 01_baselines.R.
score <- function(df) {
  df |>
    group_by(year) |>
    mutate(day_type = if_else(peak_mw >= quantile(peak_mw, 0.95), "extreme (top 5% of year)", "normal")) |>
    ungroup() |>
    tidyr::pivot_longer(c(model, ercot), names_to = "forecast", values_to = "predicted") |>
    filter(!is.na(predicted)) |>
    mutate(error = predicted - peak_mw) |>
    group_by(day_type, forecast) |>
    summarise(days     = n(),
              mae_mw   = round(mean(abs(error)), 1),
              mape_pct = round(100 * mean(abs(error) / peak_mw), 2),
              bias_mw  = round(mean(error), 1),
              worst_mw = round(max(abs(error))),
              .groups = "drop") |>
    arrange(day_type, mae_mw)
}

evaluate <- function(df, label) {
  scored <- df |> mutate(model = predict_peak(df), ercot = ercot_forecast_peak_mw)
  cat("\n==", label, "==\n")
  print(as.data.frame(score(scored)), row.names = FALSE)
  overall <- scored |> summarise(model = mean(abs(model - peak_mw)),
                                 ercot = mean(abs(ercot - peak_mw), na.rm = TRUE))
  cat(sprintf("Overall MAE: model %.0f MW vs ERCOT %.0f MW (model/ERCOT = %.2f; plan goal <= 1.10)\n",
              overall$model, overall$ercot, overall$model / overall$ercot))
  invisible(scored)
}

evaluate(valid, "validation (2024)")
if (SCORE_TEST) {
  scored_test <- evaluate(test, "TEST (2025+), final")
  dir.create("outputs/forecast", recursive = TRUE, showWarnings = FALSE)
  write_csv(scored_test, "outputs/forecast/test_predictions.csv")
}

# Stage 1 baselines: how far off are the simple forecasts and ERCOT's own forecast?
#
# Target: each day's peak hourly demand (Central local date).
# Forecasts compared:
#   same_hour_yesterday  - yesterday's hourly profile. NOTE: slightly optimistic,
#                          because a forecast issued the morning before cannot know all of yesterday.
#   same_hour_last_week  - the same weekday one week earlier (fully known at issue time).
#   ercot                - ERCOT's day-ahead forecast as reported to EIA (DF series).
#
# Baselines need no training, so they are scored on every day with data. The test-period
# table (2025 onward) is the one to compare the real model against later.
#
# Run from the repo root:  Rscript models/R/01_baselines.R

suppressPackageStartupMessages({ library(dplyr); library(tidyr); library(readr) })
source("models/R/db.R")

con <- gw_connect()
hourly <- dbGetQuery(con, "
  select local_date, local_hour, demand_mw, ercot_forecast_mw
  from marts.fct_demand_hourly
  where not is_missing")
dbDisconnect(con)
stopifnot(nrow(hourly) > 0)

# One value per local date and hour (the repeated hour on fall-back DST days is averaged).
hourly <- hourly |>
  group_by(local_date, local_hour) |>
  summarise(demand_mw = mean(demand_mw), ercot_forecast_mw = mean(ercot_forecast_mw), .groups = "drop")

lagged <- function(days) {
  hourly |> transmute(local_date = local_date + days, local_hour, lag_mw = demand_mw)
}

daily <- hourly |>
  left_join(lagged(1) |> rename(yesterday_mw = lag_mw), by = c("local_date", "local_hour")) |>
  left_join(lagged(7) |> rename(last_week_mw = lag_mw), by = c("local_date", "local_hour")) |>
  group_by(local_date) |>
  summarise(
    n_hours             = n(),
    actual              = max(demand_mw),
    same_hour_yesterday = if (all(is.na(yesterday_mw))) NA else max(yesterday_mw, na.rm = TRUE),
    same_hour_last_week = if (all(is.na(last_week_mw))) NA else max(last_week_mw, na.rm = TRUE),
    ercot               = if (all(is.na(ercot_forecast_mw))) NA else max(ercot_forecast_mw, na.rm = TRUE),
    .groups = "drop"
  ) |>
  filter(n_hours >= 23) |> # drop partial first/last days
  mutate(
    year   = as.integer(format(local_date, "%Y")),
    month  = as.integer(format(local_date, "%m")),
    season = case_when(month %in% 6:9 ~ "summer (Jun-Sep)",
                       month %in% c(12, 1, 2) ~ "winter (Dec-Feb)",
                       TRUE ~ "shoulder"),
    period = if_else(local_date >= as.Date("2025-01-01"), "test (2025+)", "train (before 2025)")
  ) |>
  group_by(year) |>
  # "Extreme" = the year's top 5% peak days. Defined per year because the grid grows.
  mutate(day_type = if_else(actual >= quantile(actual, 0.95), "extreme (top 5% of year)", "normal")) |>
  ungroup()

long <- daily |>
  pivot_longer(c(same_hour_yesterday, same_hour_last_week, ercot),
               names_to = "forecast", values_to = "predicted") |>
  filter(!is.na(predicted)) |>
  mutate(error = predicted - actual)

score <- function(df, ...) {
  df |>
    group_by(..., forecast) |>
    summarise(
      days     = n(),
      mae_mw   = mean(abs(error)),
      mape_pct = 100 * mean(abs(error) / actual),
      rmse_mw  = sqrt(mean(error^2)),
      bias_mw  = mean(error),
      worst_mw = max(abs(error)),
      .groups = "drop"
    ) |>
    mutate(across(where(is.double), \(x) round(x, 1))) |>
    arrange(..., mae_mw)
}

out <- "outputs/baselines"
dir.create(out, recursive = TRUE, showWarnings = FALSE)
tables <- list(
  overall          = score(long),
  by_period        = score(long, period),
  by_year          = score(long, year),
  by_season        = score(long, season),
  by_day_type      = score(long, day_type),
  test_by_day_type = score(filter(long, period == "test (2025+)"), day_type)
)
for (n in names(tables)) write_csv(tables[[n]], file.path(out, paste0(n, ".csv")))
write_csv(daily, file.path(out, "daily_peaks.csv"))

cat(sprintf("Days scored: %d (%s to %s)\n\n", nrow(daily), min(daily$local_date), max(daily$local_date)))
for (n in names(tables)) {
  cat("==", n, "==\n")
  print(as.data.frame(tables[[n]]), row.names = FALSE)
  cat("\n")
}

# Stage 4: export CSVs for the Tableau Public dashboard.
#
# Tableau Public cannot connect to PostgreSQL, so the dashboard reads these files.
# Re-run after the models, then refresh the extract in Tableau and republish.
#
# Run from the repo root (after 02, 03 and 04):  Rscript models/R/05_export_tableau.R
#
# Every forecast here is out of sample: 2023-2024 come from rolling quarterly refits
# (03_ranges.R) and 2025 from the frozen model scored once (02_forecast_model.R).

suppressPackageStartupMessages({ library(dplyr); library(tidyr); library(readr) })
source("models/R/db.R")

out <- "dashboard/data"
dir.create(out, recursive = TRUE, showWarnings = FALSE)

con <- gw_connect()
days <- dbGetQuery(con, "
  select f.local_date, f.peak_mw, f.peak_local_hour, f.ercot_forecast_peak_mw,
         f.wx_temp_max_f, f.wx_temp_min_f, f.is_holiday, f.holiday_name,
         p.max_hourly_price_usd_mwh, p.is_stress
  from marts.fct_daily_features f
  left join marts.fct_daily_prices p using (local_date)
  where f.local_date between '2023-01-01' and '2025-12-31' and f.n_hours >= 23")
dbDisconnect(con)

gw <- bind_rows(
  read_csv("outputs/ranges/calibration_forecasts_2023_2024.csv", show_col_types = FALSE) |>
    select(local_date, grid_watch),
  read_csv("outputs/forecast/test_predictions.csv", show_col_types = FALSE) |>
    select(local_date, grid_watch)
)
ranges <- read_csv("outputs/ranges/test_ranges_2025.csv", show_col_types = FALSE) |>
  transmute(local_date, range_low_mw = c_lo, range_high_mw = c_hi)
stress <- read_csv("outputs/stress/oos_predictions.csv", show_col_types = FALSE) |>
  transmute(local_date, stress_chance = regime)

daily <- days |>
  left_join(gw, by = "local_date") |>
  left_join(ranges, by = "local_date") |>
  left_join(stress, by = "local_date") |>
  arrange(local_date) |>
  group_by(year = as.integer(format(local_date, "%Y"))) |>
  mutate(day_type = if_else(peak_mw >= quantile(peak_mw, 0.95), "Extreme (top 5% of year)", "Normal")) |>
  ungroup() |>
  mutate(
    month = as.integer(format(local_date, "%m")),
    season = case_when(month %in% 6:9 ~ "Summer (Jun-Sep)",
                       month %in% c(12, 1, 2) ~ "Winter (Dec-Feb)",
                       TRUE ~ "Spring/Fall"),
    grid_watch_error_mw = grid_watch - peak_mw,
    ercot_error_mw      = ercot_forecast_peak_mw - peak_mw,
    closer = case_when(is.na(grid_watch) | is.na(ercot_forecast_peak_mw) ~ NA_character_,
                       abs(grid_watch_error_mw) < abs(ercot_error_mw) ~ "Grid Watch",
                       abs(grid_watch_error_mw) > abs(ercot_error_mw) ~ "ERCOT",
                       TRUE ~ "Tie"),
    in_range = if_else(is.na(range_low_mw), NA, peak_mw >= range_low_mw & peak_mw <= range_high_mw),
    risk_level = case_when(is.na(stress_chance) ~ NA_character_,
                           stress_chance < 0.05 ~ "Low",
                           stress_chance < 0.20 ~ "Moderate",
                           TRUE ~ "Elevated"),
    across(c(peak_mw, ercot_forecast_peak_mw, grid_watch, range_low_mw, range_high_mw,
             grid_watch_error_mw, ercot_error_mw), \(x) round(x)),
    across(c(wx_temp_max_f, wx_temp_min_f), \(x) round(x, 1)),
    max_hourly_price_usd_mwh = round(max_hourly_price_usd_mwh, 2),
    stress_chance = round(stress_chance, 4)
  )
write_csv(daily, file.path(out, "daily_history.csv"), na = "")

# Long form for line charts: one row per day and series.
daily |>
  select(local_date, Actual = peak_mw, ERCOT = ercot_forecast_peak_mw, `Grid Watch` = grid_watch) |>
  pivot_longer(-local_date, names_to = "series", values_to = "peak_mw") |>
  filter(!is.na(peak_mw)) |>
  write_csv(file.path(out, "daily_history_long.csv"))

# Accuracy tables, one tidy file.
acc <- bind_rows(
  read_csv("outputs/forecast/test_scores.csv", show_col_types = FALSE) |> mutate(period = "2025 test"),
  read_csv("outputs/forecast/validation_scores.csv", show_col_types = FALSE) |> mutate(period = "2024 validation")
) |>
  mutate(forecast = recode(forecast, grid_watch = "Grid Watch", ercot = "ERCOT", gam = "GAM only",
                           xgboost = "Boosted trees only", same_hour_last_week = "Same hour last week"))
write_csv(acc, file.path(out, "accuracy.csv"))

file.copy("outputs/ranges/coverage_2025.csv", file.path(out, "range_coverage_2025.csv"), overwrite = TRUE)
file.copy("outputs/stress/reliability.csv", file.path(out, "stress_reliability.csv"), overwrite = TRUE)
file.copy("outputs/forecast/gam_temperature_curves.csv", file.path(out, "temperature_curves.csv"), overwrite = TRUE)

cat(sprintf("Wrote %s: %d days (%s..%s)\n", out, nrow(daily), min(daily$local_date), max(daily$local_date)))
print(list.files(out))

# ---- Combined files (also used by the web dashboard) --------------------------------
# History 2023-2026, all out of sample. 80% ranges exist from 2025 on.
b26 <- read_csv("outputs/backtest_2026/predictions.csv", show_col_types = FALSE)
con <- gw_connect()
d26 <- dbGetQuery(con, "
  select f.local_date, f.peak_mw, f.ercot_forecast_peak_mw, p.is_stress
  from marts.fct_daily_features f left join marts.fct_daily_prices p using (local_date)
  where f.local_date >= '2026-01-01' and f.n_hours >= 23")
latest <- dbGetQuery(con, "
  select target_date, issued_at, peak_mw, range_low_mw, range_high_mw, stress_chance, risk_level, model_version
  from forecasts.official order by target_date desc limit 1")
dbDisconnect(con)

hist26 <- d26 |>
  inner_join(b26 |> select(local_date, grid_watch, range_low_mw, range_high_mw), by = "local_date") |>
  left_join(stress, by = "local_date")
history <- bind_rows(
  daily |> select(local_date, peak_mw, ercot_forecast_peak_mw, grid_watch, range_low_mw, range_high_mw,
                  stress_chance, is_stress),
  hist26 |> select(local_date, peak_mw, ercot_forecast_peak_mw, grid_watch, range_low_mw, range_high_mw,
                   stress_chance, is_stress)
) |>
  arrange(local_date) |>
  transmute(date = format(local_date, "%Y-%m-%d"), year = as.integer(substr(date, 1, 4)),
            actual_mw = round(peak_mw), grid_watch_mw = round(grid_watch), ercot_mw = round(ercot_forecast_peak_mw),
            range_low_mw = round(range_low_mw), range_high_mw = round(range_high_mw),
            stress_chance = round(stress_chance, 4), stress_day = is_stress)
write_csv(history, file.path(out, "history_2023_2026.csv"), na = "")

label_group <- function(g) recode(g, "all days" = "All days", "normal" = "Normal days",
                                  "extreme (top 5% of year)" = "Top 5% days", "summer (Jun-Sep)" = "Summer",
                                  "winter (Dec-Feb)" = "Winter", "shoulder" = "Spring/fall")
acc2 <- bind_rows(
  read_csv("outputs/forecast/test_scores.csv", show_col_types = FALSE) |> mutate(period = "2025 test"),
  read_csv("outputs/backtest_2026/point_scores.csv", show_col_types = FALSE) |> mutate(period = "2026 holdout")
) |>
  filter(forecast %in% c("grid_watch", "ercot", "same_hour_last_week")) |>
  transmute(period, group = label_group(group),
            forecast = recode(forecast, grid_watch = "Grid Watch", ercot = "ERCOT", same_hour_last_week = "Same hour last week"),
            days, mae_mw, bias_mw)
write_csv(acc2, file.path(out, "accuracy_summary.csv"))

cov2 <- bind_rows(
  read_csv("outputs/ranges/coverage_2025.csv", show_col_types = FALSE) |>
    filter(method == "C adaptive") |> select(-method) |> mutate(period = "2025 test"),
  read_csv("outputs/backtest_2026/range_coverage.csv", show_col_types = FALSE) |> mutate(period = "2026 holdout")
) |>
  transmute(period, group = label_group(group), days, coverage_pct, below_pct, above_pct, avg_width_mw)
write_csv(cov2, file.path(out, "range_coverage.csv"))

write_csv(latest |> transmute(target_date = format(target_date, "%Y-%m-%d"),
                              issued_at = format(issued_at, "%Y-%m-%dT%H:%M:%S%z", tz = "America/Chicago"),
                              peak_mw = round(peak_mw), range_low_mw = round(range_low_mw),
                              range_high_mw = round(range_high_mw), stress_chance = round(stress_chance, 4),
                              risk_level, model_version),
          file.path(out, "latest_forecast.csv"))
cat("Wrote combined files: history_2023_2026, accuracy_summary, range_coverage, latest_forecast\n")

# Long form of the 2023-2026 history for Tableau line charts (one row per day and series).
history |>
  select(date, year, Actual = actual_mw, `Grid Watch` = grid_watch_mw, ERCOT = ercot_mw,
         `Range low` = range_low_mw, `Range high` = range_high_mw) |>
  pivot_longer(-c(date, year), names_to = "series", values_to = "peak_mw") |>
  filter(!is.na(peak_mw)) |>
  write_csv(file.path(out, "history_long_2023_2026.csv"))

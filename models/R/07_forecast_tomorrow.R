# Live: forecast tomorrow's peak, 80% range and stress chance, and save it.
#
# Run from the repo root after the collector and dbt:  Rscript models/R/07_forecast_tomorrow.R
# Optional: a target date (must be in the future), e.g. Rscript ... 2026-12-20
#
# - Refits the frozen design (GAM + xgboost with saved settings) on every day with a
#   known peak, then predicts the target day from its day-ahead features.
# - The 80% range continues the adaptive walk: 2025 test -> 2026 backtest -> every
#   official live forecast so far -> the target day.
# - Stress chance comes from the recent-stress GAM refit on all labeled days.
# - The row is inserted into forecasts.daily_forecast. The database rejects it if the
#   target day has already started, and never allows it to be edited afterwards.

source("models/R/features.R")
set.seed(2026)

today_central <- as.Date(format(Sys.time(), tz = "America/Chicago"))
args <- commandArgs(trailingOnly = TRUE)
target <- if (length(args) >= 1) as.Date(args[1]) else today_central + 1
if (target <= today_central) stop("target date must be after today (Central): ", target)

# ---- Point forecast ------------------------------------------------------------------
features   <- load_features(keep_dates = target)
predictors <- predictor_names(features)
row <- filter(features, local_date == target)
if (nrow(row) != 1) stop("no complete day-ahead features for ", target,
                         " (is tomorrow's weather forecast loaded? run the collector + dbt)")
train <- filter(features, local_date < target, !is.na(peak_mw), n_hours >= 23)
g <- fit_gam(train)
x <- fit(saved_xgb_workflow(train, predictors), data = train)
fc <- predict_ensemble(row, g, x)

# ---- 80% range -----------------------------------------------------------------------
size_model <- readRDS("outputs/state/size_model.rds")
fc$size <- as.numeric(predict(size_model, newdata = mutate(fc, temp_swing = abs(wx_temp_mean_f_delta)),
                              type = "response"))
actuals <- select(features, local_date, actual = peak_mw)
history <- bind_rows(
  read_csv("outputs/ranges/test_ranges_2025.csv", show_col_types = FALSE) |>
    select(local_date, grid_watch, size, peak_mw),
  read_csv("outputs/backtest_2026/predictions.csv", show_col_types = FALSE) |>
    select(local_date, grid_watch, size, peak_mw)
)
con <- gw_connect()
live <- dbGetQuery(con, "select target_date as local_date, peak_mw as grid_watch, range_size as size
                         from forecasts.official where target_date < $1", params = list(target)) |>
  filter(local_date > max(history$local_date)) |>
  left_join(actuals, by = "local_date") |>
  rename(peak_mw = actual)
walk_in <- bind_rows(history, live,
                     tibble(local_date = target, grid_watch = fc$grid_watch, size = fc$size, peak_mw = NA_real_))
pool0 <- read_csv("outputs/ranges/calibration_scores_2024.csv", show_col_types = FALSE)$score
rng <- aci_walk(walk_in, pool = pool0)$df |> filter(local_date == target)

# ---- Stress chance ----------------------------------------------------------------------
sd <- stress_data(keep_dates = target)
s_train <- filter(sd, local_date < target - 1, !is.na(y))   # labels known at issue time (D-2)
s_row <- filter(sd, local_date == target)
stress_chance <- if (nrow(s_row) == 1) stress_prob(STRESS_F_REGIME, s_train, s_row) else NA_real_
if (is.na(stress_chance)) stop("could not compute stress chance for ", target)

# ---- Save ----------------------------------------------------------------------------
version <- paste0("gam+xgb-v1@", tryCatch(system("git rev-parse --short HEAD", intern = TRUE),
                                          error = function(e) "unknown"))
inputs <- jsonlite::toJSON(list(
  temp_max_f = round(row$wx_temp_max_f, 1), temp_min_f = round(row$wx_temp_min_f, 1),
  temp_mean_change_vs_last_week_f = round(row$wx_temp_mean_f_delta, 1),
  last_week_avg_peak_mw = round(row$level), is_holiday = row$is_holiday == 1,
  trained_through = as.character(max(train$local_date)),
  stress_rate_90 = round(s_row$stress_rate_90, 3)
), auto_unbox = TRUE)
invisible(dbExecute(con, "
  insert into forecasts.daily_forecast
    (target_date, model_version, peak_mw, gam_mw, xgboost_mw, range_low_mw, range_high_mw,
     range_size, stress_chance, risk_level, inputs)
  values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::jsonb)",
  params = list(target, version, fc$grid_watch, fc$gam, fc$xgboost, rng$lo, rng$hi,
                fc$size, stress_chance, risk_level(stress_chance), as.character(inputs))))
dbDisconnect(con)

cat(sprintf("Grid Watch forecast for %s: peak %.1f GW (80%% range %.1f-%.1f GW), stress chance %.0f%% (%s)\n",
            format(target, "%a %b %d, %Y"), fc$grid_watch / 1000, rng$lo / 1000, rng$hi / 1000,
            100 * stress_chance, risk_level(stress_chance)))

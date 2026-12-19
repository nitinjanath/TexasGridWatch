# Winter Storm Uri backtest (February 2021): what would Grid Watch have flagged?
#
# Run from the repo root:  Rscript models/R/08_uri_backtest.R
#
# The plan sets no target here: report what the model would have flagged, and where it
# failed. Read the results with these caveats, all of which make Grid Watch look BETTER
# or the comparison less clean than a live forecast in 2021 would have been:
#
#  1. Observed weather, not forecasts. Open-Meteo's archived day-ahead forecasts start
#     mid-2021, so Uri is fed the weather that actually happened (ERA5). A real
#     day-ahead forecast would have carried its own errors.
#  2. Trained on later years. The frozen design is fit on 2021-09 .. 2026 (everything
#     except Uri itself), so it has seen later cold snaps (Dec 2022) that a 2021 model
#     would not have.
#  3. "Actual" demand is load served. From Feb 15 to 18 ERCOT ordered rotating outages
#     (up to about 20 GW at the worst point), so the recorded peaks are far below what
#     Texans would have used. A forecast above the recorded peak on those days is not
#     simply an error.
#  4. The model's "last week" demand level comes from the same curtailed days from
#     Feb 17 on, which drags its forecasts down after the outages start.
#  5. Ranges are scaled split conformal (2024 scores) without the live adaptive updates.

source("models/R/features.R")
set.seed(2026)

WINDOW <- c(as.Date("2021-01-25"), as.Date("2021-03-07"))
URI    <- c(as.Date("2021-02-10"), as.Date("2021-02-20"))

# ---- Daily features from OBSERVED weather -------------------------------------------
con <- gw_connect()
obs <- dbGetQuery(con, "
  select location_id, hour_start_utc, temperature_f
  from staging.stg_weather_observed_hourly
  where hour_start_utc >= '2020-12-15' and hour_start_utc < '2021-04-01'")
base_raw <- dbGetQuery(con, "select * from marts.fct_daily_features order by local_date")
dbDisconnect(con)

# Same definitions as dbt's fct_weather_forecast_hourly + fct_daily_features:
# statewide hourly mean of the 9 cities, then daily max/min/mean, 5 PM and 7 AM values,
# and each city's daily high and low (Central local dates).
obs <- obs |>
  mutate(local = format(hour_start_utc, tz = "America/Chicago", format = "%Y-%m-%d %H"),
         local_date = as.Date(substr(local, 1, 10)), local_hour = as.integer(substr(local, 12, 13)))
obs_hourly <- obs |>
  group_by(hour_start_utc, local_date, local_hour) |>
  summarise(temp_mean_f = mean(temperature_f), n = n(), .groups = "drop") |>
  filter(n == 9)
city_long <- obs
obs_daily <- obs_hourly |>
  group_by(local_date) |>
  summarise(n_weather_hours = n(),
            wx_temp_max_f = max(temp_mean_f), wx_temp_min_f = min(temp_mean_f), wx_temp_mean_f = mean(temp_mean_f),
            wx_temp_5pm_f = temp_mean_f[local_hour == 17][1], wx_temp_7am_f = temp_mean_f[local_hour == 7][1],
            .groups = "drop") |>
  left_join(city_long |>
              group_by(local_date, location_id) |>
              summarise(mx = max(temperature_f), mn = min(temperature_f), .groups = "drop") |>
              pivot_wider(names_from = location_id, values_from = c(mx, mn), names_glue = "wx_{location_id}_{ifelse(.value == 'mx', 'max', 'min')}_f"),
            by = "local_date")

wx_cols <- intersect(names(obs_daily), names(base_raw))
raw_obs <- base_raw |>
  select(-all_of(setdiff(wx_cols, "local_date")), -has_weather_forecast) |>
  left_join(obs_daily |> select(all_of(wx_cols)), by = "local_date") |>
  mutate(has_weather_forecast = !is.na(n_weather_hours) & n_weather_hours >= 23)
raw_obs <- raw_obs[, names(base_raw)]

uri_feat <- load_features(raw = raw_obs, min_date = WINDOW[1]) |>
  filter(local_date >= WINDOW[1], local_date <= WINDOW[2])
stopifnot(nrow(uri_feat) > 30)

# ---- Point forecast: frozen design, trained on everything except the window ---------
train      <- load_features() |> filter(!is.na(peak_mw), n_hours >= 23)
predictors <- predictor_names(train)
g <- fit_gam(train)
x <- fit(saved_xgb_workflow(train, predictors), data = train)
pred <- predict_ensemble(uri_feat, g, x)

# ---- 80% range (scaled split conformal) ---------------------------------------------
size_model <- readRDS("outputs/state/size_model.rds")
pool <- read_csv("outputs/ranges/calibration_scores_2024.csv", show_col_types = FALSE)$score
q <- quantile(pool, c(RANGE_ALPHA / 2, 1 - RANGE_ALPHA / 2), names = FALSE)
pred <- pred |>
  mutate(size = as.numeric(predict(size_model, newdata = mutate(pred, temp_swing = abs(wx_temp_mean_f_delta)), type = "response")),
         range_low = grid_watch * (1 + size * q[1]), range_high = grid_watch * (1 + size * q[2]))

# ---- Stress chance ---------------------------------------------------------------------
s_train <- stress_data() |> filter(!is.na(y))
s_uri   <- stress_data(raw = raw_obs, min_date = WINDOW[1]) |> filter(local_date >= WINDOW[1], local_date <= WINDOW[2])
s_uri$stress_chance <- stress_prob(STRESS_F_REGIME, s_train, s_uri)

con <- gw_connect()
prices <- dbGetQuery(con, "select local_date, max_hourly_price_usd_mwh, is_stress from marts.fct_daily_prices
                           where local_date between $1 and $2", params = list(WINDOW[1], WINDOW[2]))
dbDisconnect(con)

out <- pred |>
  select(local_date, actual_served_mw = peak_mw, ercot_mw = ercot_forecast_peak_mw, grid_watch,
         range_low, range_high, temp_min_f = wx_temp_min_f, temp_max_f = wx_temp_max_f, level) |>
  left_join(s_uri |> select(local_date, stress_chance, near_record, stress_rate_90), by = "local_date") |>
  left_join(prices, by = "local_date") |>
  mutate(in_uri = local_date >= URI[1] & local_date <= URI[2],
         risk = risk_level(stress_chance),
         across(c(grid_watch, range_low, range_high, level), round),
         across(c(temp_min_f, temp_max_f), \(v) round(v, 1)),
         stress_chance = round(stress_chance, 3),
         max_hourly_price_usd_mwh = round(max_hourly_price_usd_mwh))

cat("==== Winter Storm Uri backtest (observed weather; see caveats in the script) ====\n")
print(as.data.frame(out |> filter(local_date >= as.Date("2021-02-08"), local_date <= as.Date("2021-02-22")) |>
                      select(local_date, temp_min_f, actual_served_mw, ercot_mw, grid_watch, range_low, range_high,
                             stress_chance, risk, max_hourly_price_usd_mwh)), row.names = FALSE)

before <- filter(out, local_date < as.Date("2021-02-10") | local_date > as.Date("2021-02-22"))
cat(sprintf("\nOutside the storm (%d days): Grid Watch MAE %.0f MW, ERCOT MAE %.0f MW\n", nrow(before),
            mean(abs(before$grid_watch - before$actual_served_mw)), mean(abs(before$ercot_mw - before$actual_served_mw), na.rm = TRUE)))
pre <- filter(out, local_date >= as.Date("2021-02-10"), local_date <= as.Date("2021-02-14"))
cat(sprintf("Feb 10-14, before outages (%d days): Grid Watch MAE %.0f MW, ERCOT MAE %.0f MW\n", nrow(pre),
            mean(abs(pre$grid_watch - pre$actual_served_mw)), mean(abs(pre$ercot_mw - pre$actual_served_mw), na.rm = TRUE)))
st <- filter(out, in_uri)
cat(sprintf("Stress days in Feb 10-20: %d of %d; days Grid Watch rated Elevated: %d; Moderate: %d\n",
            sum(st$is_stress, na.rm = TRUE), nrow(st), sum(st$risk == "Elevated", na.rm = TRUE), sum(st$risk == "Moderate", na.rm = TRUE)))
cat(sprintf("Coldest statewide forecast-day low in training data: %.1f F; Uri's coldest: %.1f F\n",
            min(train$wx_temp_min_f), min(out$temp_min_f, na.rm = TRUE)))

dir.create("outputs/uri_2021", recursive = TRUE, showWarnings = FALSE)
write_csv(out, "outputs/uri_2021/daily.csv")

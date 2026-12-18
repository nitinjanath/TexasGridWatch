# Stage 3c: chance that tomorrow is a stress (price-spike) day.
#
# Run from the repo root:  Rscript models/R/04_stress_risk.R
#
# ---------------------------------------------------------------------------
# DESIGN NOTES
#
# Label: a stress day has at least one hour with real-time hub-average price
# >= $500/MWh (dbt: marts.fct_daily_prices.is_stress). $1,000 is a sensitivity check.
#
# The grid changed under us: stress days went from 26-34 a year (2022-2023) to 9
# (2024) and 3 (2025), most likely because of the battery and solar build-out.
# A model that only knows weather and demand will keep predicting 2023-style risk.
# So the main model also sees the recent stress rate (share of stress days in the
# last ~90 known days), which lets it follow the regime change.
#
# Evaluation: 2025 alone has 3 stress days, too few to check calibration. Instead,
# every quarter from 2023 Q1 to 2025 Q4 is predicted by a model refit on all data
# before that quarter (rolling origin), so all scored predictions are out of sample.
#
# Models (each must beat the one before it):
#   simple   - plan's simple version: share of past days with similar forecast
#              temperatures (high and low within 3F) that were stress days.
#   weather  - logistic GAM on forecast temperatures and how close demand is running
#              to the past year's record, without the recent-stress feature.
#   regime   - weather + recent stress rate (the model we use).
#
# "Calibrated" means: of the days given ~30%, about 30% were stressed. Checked with a
# reliability table (and plot data for the dashboard) plus Brier score.
# Brier skill > 0 means better than always predicting the past overall stress rate.
# ---------------------------------------------------------------------------

source("models/R/features.R")

con <- gw_connect()
prices <- dbGetQuery(con, "select local_date, is_stress, is_stress_1000, max_hourly_price_usd_mwh from marts.fct_daily_prices")
peaks  <- dbGetQuery(con, "select local_date, peak_mw from marts.fct_daily_peak order by local_date")
dbDisconnect(con)

# Rolling quantities known at issue time (only days up to D-2).
peaks <- peaks |> arrange(local_date) |> left_join(prices, by = "local_date")
known_window <- function(x, from, to, f, min_n) {
  vapply(seq_along(x), function(i) {
    j <- (i - from):(i - to); j <- j[j > 0]; v <- x[j]; v <- v[!is.na(v)]
    if (length(v) < min_n) NA_real_ else f(v)
  }, numeric(1))
}
peaks <- peaks |> mutate(
  record_365     = known_window(peak_mw, 366, 2, max, 300),
  stress_rate_90 = known_window(as.numeric(is_stress), 92, 2, mean, 60)
)

d <- load_features() |>
  select(local_date, year, month, day_of_year, level, wx_temp_max_f, wx_temp_min_f, wx_temp_mean_f_delta) |>
  inner_join(peaks |> select(local_date, is_stress, is_stress_1000, max_hourly_price_usd_mwh,
                             record_365, stress_rate_90), by = "local_date") |>
  filter(!is.na(is_stress), !is.na(record_365), !is.na(stress_rate_90)) |>
  mutate(near_record = level / record_365,
         y = as.integer(is_stress), y1000 = as.integer(is_stress_1000)) |>
  arrange(local_date)
cat(sprintf("Days %d (%s..%s), stress days %d\n", nrow(d), min(d$local_date), max(d$local_date), sum(d$y)))

# ---- Models -------------------------------------------------------------------
simple_prob <- function(train, test) {
  vapply(seq_len(nrow(test)), function(i) {
    sim <- abs(train$wx_temp_max_f - test$wx_temp_max_f[i]) <= 3 &
           abs(train$wx_temp_min_f - test$wx_temp_min_f[i]) <= 3
    if (sum(sim) >= 10) mean(train$y[sim]) else mean(train$y)
  }, numeric(1))
}
f_weather <- y ~ s(wx_temp_max_f, k = 5) + s(wx_temp_min_f, k = 5) + s(near_record, k = 4)
f_regime  <- update(f_weather, . ~ . + s(stress_rate_90, k = 4))
gam_prob <- function(formula, train, test, outcome = "y") {
  formula <- update(formula, as.formula(paste(outcome, "~ .")))
  m <- gam(formula, data = train, family = binomial, method = "REML")
  as.numeric(predict(m, newdata = test, type = "response"))
}

# ---- Rolling-origin out-of-sample predictions, 2023 Q1 .. 2025 Q4 -------------
quarters <- seq(as.Date("2023-01-01"), as.Date("2025-10-01"), by = "quarter")
oos <- bind_rows(lapply(quarters, function(q) {
  q_end <- seq(q, by = "quarter", length.out = 2)[2] - 1
  # Training rows must be fully known before the first forecast of the quarter (D-2).
  tr <- filter(d, local_date <= q - 2)
  te <- filter(d, local_date >= q, local_date <= q_end)
  te |> mutate(
    climatology = mean(tr$y),
    simple  = simple_prob(tr, te),
    weather = gam_prob(f_weather, tr, te),
    regime  = gam_prob(f_regime, tr, te),
    regime_1000 = gam_prob(f_regime, tr, te, outcome = "y1000")
  )
}))

# ---- Scores --------------------------------------------------------------------
brier <- function(p, y) mean((p - y)^2)
auc <- function(p, y) {  # probability a random stress day is ranked above a random calm day
  r <- rank(p); n1 <- sum(y); n0 <- length(y) - n1
  if (n1 == 0 || n0 == 0) return(NA_real_)
  (sum(r[y == 1]) - n1 * (n1 + 1) / 2) / (n1 * n0)
}
score_tbl <- function(df, outcome = "y", models = c("climatology", "simple", "weather", "regime")) {
  ref <- brier(df$climatology, df[[outcome]])
  bind_rows(lapply(models, function(m) tibble(
    model = m, days = nrow(df), stress_days = sum(df[[outcome]]),
    mean_predicted_pct = round(100 * mean(df[[m]]), 1),
    observed_pct = round(100 * mean(df[[outcome]]), 1),
    brier = round(brier(df[[m]], df[[outcome]]), 4),
    brier_skill = round(1 - brier(df[[m]], df[[outcome]]) / ref, 3),
    # climatology is constant within each quarter, so its ranking is meaningless
    auc = if (m == "climatology") NA_real_ else round(auc(df[[m]], df[[outcome]]), 3)
  )))
}

cat("\n==== STRESS RISK, out of sample 2023-2025 (stress = any hour >= $500/MWh) ====\n")
overall <- score_tbl(oos)
print(as.data.frame(overall), row.names = FALSE)

cat("\nBy year (does the model follow the regime change?):\n")
by_year <- bind_rows(lapply(split(oos, oos$year), function(df)
  score_tbl(df) |> mutate(year = df$year[1]))) |> relocate(year)
print(as.data.frame(by_year |> filter(model %in% c("weather", "regime"))), row.names = FALSE)

cat("\nReliability (regime model): when it says X%, how often was it a stress day?\n")
bins <- c(0, 0.02, 0.05, 0.10, 0.20, 0.35, 0.50, 1)
reliability <- oos |>
  mutate(bin = cut(regime, bins, include.lowest = TRUE)) |>
  group_by(bin) |>
  summarise(days = n(), mean_predicted_pct = round(100 * mean(regime), 1),
            observed_pct = round(100 * mean(y), 1), stress_days = sum(y), .groups = "drop")
print(as.data.frame(reliability), row.names = FALSE)

cat("\nSensitivity, stress = any hour >= $1,000/MWh (regime model):\n")
s1000 <- score_tbl(oos |> mutate(regime = regime_1000, climatology = climatology), "y1000",
                   models = c("climatology", "regime"))
print(as.data.frame(s1000), row.names = FALSE)

dir.create("outputs/stress", recursive = TRUE, showWarnings = FALSE)
write_csv(overall, "outputs/stress/scores_2023_2025.csv")
write_csv(by_year, "outputs/stress/scores_by_year.csv")
write_csv(reliability, "outputs/stress/reliability.csv")
write_csv(oos |> select(local_date, is_stress, max_hourly_price_usd_mwh, climatology, simple, weather, regime),
          "outputs/stress/oos_predictions.csv")

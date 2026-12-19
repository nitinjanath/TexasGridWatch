# Texas Grid Watch

Forecasts tomorrow's peak electricity demand on the ERCOT grid, with an honest
range and a chance that the grid will be stressed.

**Dashboard:** [Texas Grid Watch on Tableau Public](https://public.tableau.com/app/profile/nitin.janath/viz/TexasGridWatch/TexasGridWatch)

> Grid Watch is an independent project. It is **not affiliated with ERCOT**.
> Forecasts are estimates and must not be used for emergency or safety decisions.

## Layout

| Path | What it is |
|---|---|
| `cmd/collector`, `internal/` | Go collector: pulls EIA, Open-Meteo and ERCOT data into PostgreSQL |
| `db/migrations` | SQL schema (applied by `collector migrate`) |
| `data/raw` | Every raw API response, gzipped (gitignored) |
| `dbt/` | Clean tables and data tests (`staging` views, `marts` tables) |
| `models/R` | `01_baselines.R`, `02_forecast_model.R` (forecast), `03_ranges.R` (80% ranges), `04_stress_risk.R`; shared code in `features.R` |
| `outputs/` | Scored results (CSV) |
| `scripts/make_holidays.py` | Regenerates `dbt/seeds/holidays.csv` |

| `dashboard/` | CSVs for Tableau Public and a build guide (`dashboard/README.md`); also feed the web dashboard |

| `cmd/api`, `internal/api` | Go API (read-only JSON + CSV downloads) |
| `scripts/daily.sh` | The daily run: collect, test, forecast tomorrow, monitor |

## Cleaning and modeling

```sh
cd dbt && ../.venv/bin/dbt build && cd ..   # build tables + run all data tests
Rscript models/R/01_baselines.R             # baseline and ERCOT errors
Rscript models/R/02_forecast_model.R        # forecast: tune, validate on 2024, test on 2025
Rscript models/R/03_ranges.R                # 80% ranges, coverage checked on 2025
Rscript models/R/04_stress_risk.R           # chance of a price-spike day, 2023-2025 out of sample
Rscript models/R/05_export_tableau.R        # CSVs for the Tableau dashboard
Rscript models/R/06_backtest_2026.R         # second holdout year, scored like live
Rscript models/R/08_uri_backtest.R          # Winter Storm Uri, Feb 2021
./scripts/test_outage_recovery.sh           # plan test: recover from a one-day outage
```

`marts.fct_daily_features` has one row per Central date: the actual peak plus only
features known at ~10:00 Central the day before (day1 weather forecasts, demand
through D-2, calendar and holidays). A dbt test checks the lagged demand never comes
from D-1 or D.

## Baseline results (daily peak, 2022-2025)

| Forecast | Avg error | % error | Bias |
|---|---|---|---|
| ERCOT day-ahead | 1,529 MW | 2.6% | +723 MW |
| Same hour yesterday | 2,863 MW | 4.9% | ~0 |
| Same hour last week | 5,559 MW | 9.5% | ~0 |

Details by year, season and normal vs extreme days are in `outputs/baselines/`.

## Forecast results: 2025 test year (never seen in training or design)

Grid Watch = average of a GAM and gradient-boosted trees, predicting tomorrow's peak
relative to last week's level from day-ahead temperature forecasts. Design notes are
at the top of `models/R/02_forecast_model.R`.

| Forecast | All days | Summer (Jun-Sep) | Top 5% days (n=19) | Bias |
|---|---|---|---|---|
| ERCOT day-ahead | **1,613 MW** | 1,771 MW | 1,450 MW | +901 MW |
| Grid Watch | 2,121 MW | **1,733 MW** | **1,349 MW** | +197 MW |
| Same hour last week | 5,731 MW | 3,726 MW | 1,786 MW | -157 MW |

- 63% lower error than "same hour last week" and 29% lower than "same hour yesterday".
- 1.31x ERCOT's error overall (plan goal: within 1.10x). Missed.
- Slightly better than ERCOT in summer and on the highest-demand days, where ERCOT
  over-forecasts. The extreme-day sample is small (19 days), so treat that as a hint.
- Worse than ERCOT in winter and spring/fall.

## 80% ranges: 2025 test year (target: 77-83% coverage)

| Method | All | Normal | Top 5% (n=19) | Summer | Spring/fall | Winter | Avg width |
|---|---|---|---|---|---|---|---|
| A. Fixed % from past errors | 79.1% | 78.0% | 100% | 95% | 70% | 73% | 6.7 GW |
| B. Scaled split conformal | 77.2% | 78.0% | 63% | 68% | 82% | 82% | 6.7 GW |
| **C. Adaptive conformal** (used) | **80.8%** | **80.3%** | 89.5% | **79.5%** | **80.4%** | **83.1%** | 7.4 GW |

The fixed range is right on average but wrong in every season. The adaptive range widens
after misses and narrows after hits, using only outcomes known at issue time. With 19
extreme days, anything from 63% to 95% is within chance, so the extreme-day number is
not conclusive. Design notes are at the top of `models/R/03_ranges.R`.

## Second holdout: 2026 (Jan 1 - Dec 17, never seen)

Each quarter predicted by the frozen design refit on all earlier data, as live retraining
would. Script: `models/R/06_backtest_2026.R`.

| | Grid Watch | ERCOT |
|---|---|---|
| All days | 1,944 MW | **1,226 MW** (1.59x) |
| Top 5% days (n=19) | **1,280 MW** | 1,476 MW |
| Summer | 1,595 MW | **1,451 MW** |
| Winter | 2,330 MW | **1,031 MW** |
| 80% range coverage | 81.2% (normal 81.0%, extreme 84.2%, seasons 78.7-84.3%) | |

ERCOT's own forecast improved in 2026 (summer over-forecast fell from +1,317 to +469 MW),
which removed most of Grid Watch's 2025 summer edge. Grid Watch beat ERCOT on the
highest-demand days in both holdout years. The adaptive ranges stayed calibrated.

## Stress risk: out of sample, 2023-2025

A stress day has at least one hour with real-time hub-average price >= $500/MWh.
Stress days fell from 26-34 a year (2022-2023) to 9 (2024) and 3 (2025), most likely
because of the battery and solar build-out, so every quarter of 2023-2025 is predicted
by a model refit on earlier data only (1,069 days, 45 stress days).

| Model | Brier | Skill vs base rate | AUC |
|---|---|---|---|
| Simple: share of past days with similar temperatures | 0.0350 | 0.155 | 0.75 |
| Weather GAM | 0.0350 | 0.154 | 0.85 |
| Weather + recent stress rate (used live) | 0.0366 | 0.116 | 0.85 |

- The GAMs rank risky days much better than the simple version but do not beat it on
  Brier overall. The recent-stress model is best in 2024 and 2025 (the post-shift grid)
  and worse in 2023, which is why it is used for live forecasts.
- Calibrated up to ~35% (days given 20-35% were stressed 33% of the time); overconfident
  above that (16 days given 40-53%, 3 stressed). Show high values as "elevated".
- 2025 has 3 stress days, too few to judge. At the $1,000 threshold: skill 0.197, AUC 0.84.
- 2026 (second holdout, 6 stress days): the recent-stress model again beats weather-only
  (Brier skill 0.132 vs 0.069, AUC 0.76).

## Go live

```sh
./scripts/daily.sh                   # collect -> dbt build + tests -> forecast tomorrow -> drift check
go build -o bin/api ./cmd/api && ./bin/api   # http://localhost:8080
```

- `models/R/07_forecast_tomorrow.R` refits on every known day and saves tomorrow's peak,
  80% range and stress chance to `forecasts.daily_forecast`. The database **rejects a
  forecast issued after its day has started and blocks any edit or delete**; the first
  forecast issued for a day is the official one (`forecasts.official`).
- dbt scores each official forecast once its day is over (`marts.fct_live_scores`) and
  `marts.fct_live_monitor` flags drift over the last 28 scored days.
- If a run is missed, the next one fills the data gap (10-day lookback); the missed day
  simply has no official forecast. `scripts/test_outage_recovery.sh` proves it on a copy of
  the database: it deletes a day, checks the data tests fail, runs the daily job and checks
  all 24 hours are back and every test passes (passed 2026-12-19).

API:

| Endpoint | Returns |
|---|---|
| `GET /v1/forecast/latest`, `GET /v1/forecast/{YYYY-MM-DD}` | Official forecast, range, stress chance, inputs |
| `GET /v1/scores?from=&to=` | Live forecasts vs actual and ERCOT (default last 30 days) |
| `GET /v1/status` | Drift check |
| `GET /v1/downloads`, `GET /v1/downloads/{file}.csv` | Out-of-sample history for download |

Schedule it every morning (macOS). Keep the repo outside Desktop/Documents/Downloads:
macOS blocks background jobs from reading those folders.

```sh
sed "s#REPO_PATH#$PWD#g" scripts/com.gridwatch.daily.plist > ~/Library/LaunchAgents/com.gridwatch.daily.plist
launchctl load ~/Library/LaunchAgents/com.gridwatch.daily.plist
# remove: launchctl unload ~/Library/LaunchAgents/com.gridwatch.daily.plist
```

## Winter Storm Uri backtest (February 2021)

Script: `models/R/08_uri_backtest.R`, results in `outputs/uri_2021/daily.csv`. The plan sets
no target here: report what Grid Watch would have flagged and where it failed.

| Day | Statewide low | Recorded peak | ERCOT | Grid Watch | Stress chance | Max hourly price |
|---|---|---|---|---|---|---|
| Feb 12 | 26 F | 63.7 GW | 60.4 GW | 59.4 GW | 10% Moderate | $1,244 |
| Feb 13 | 25 F | 63.7 GW | 63.1 GW | 61.2 GW | 22% Elevated | $5,385 |
| Feb 14 | 15 F | 69.2 GW | 72.1 GW | 66.2 GW | 60% Elevated | $7,552 |
| Feb 15 | 8 F | 65.3 GW* | 76.8 GW | 71.4 GW | 84% Elevated | $8,995 |
| Feb 16 | 6 F | 46.8 GW* | 75.1 GW | 77.5 GW | 30% Elevated | $9,000 |
| Feb 17 | 24 F | 49.3 GW* | 63.6 GW | 69.1 GW | 4% Low | $9,024 |
| Feb 19 | 16 F | 58.4 GW* | 66.2 GW | 67.8 GW | 3% Low | $8,992 |

\* Load served during rotating outages, not true demand.

- **Flagged:** stress risk turned Elevated on Feb 13, two days before outages began.
- **Failed:** it rated Feb 17-19 Low while prices sat at the $9,000 cap. Uri was a supply
  failure (frozen plants and gas supply); Grid Watch sees only weather and demand, so risk
  fell as soon as temperatures rose. It also missed the Feb 9-11 price spikes and
  under-forecast the demand run-up (Feb 10-14 MAE 4.2 GW, ERCOT 4.5 GW).
- Uri was colder (5.8 F statewide low) than anything in training (15.7 F), so the model
  was extrapolating.
- **Caveats (all flatter Grid Watch):** observed weather instead of day-ahead forecasts
  (none archived before mid-2021), a model trained on later years, and non-adaptive ranges.

## Known data limits

- Open-Meteo archived day-ahead forecasts have **temperature only before 2024-01-20**
  (no humidity, wind, cloud, solar), so the model uses temperature only.
- No day-ahead weather for 2023-12-30 .. 2024-01-19 (includes the Jan 2024 cold snap).
- Winter Storm Uri (Feb 2021) predates archived day-ahead forecasts; any Uri backtest
  must use observed weather and will look better than a live forecast would have.
- EIA is missing one demand hour (2021-11-07 05:00 UTC). Documented gaps live in
  `dbt/seeds/known_source_gaps.csv`; tests fail on any undocumented gap.

## Setup

```sh
brew install go postgresql@16 && brew services start postgresql@16
createdb gridwatch
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt   # dbt
cp .env.example .env          # add your EIA key (and ERCOT login, once you have one)
go build -o bin/collector ./cmd/collector
./bin/collector migrate
```

## Collecting data

```sh
./bin/collector backfill -source eia-region       -start 2019-12-01 -end 2026-12-17
./bin/collector backfill -source eia-fuel         -start 2022-01-01 -end 2025-12-31
./bin/collector backfill -source weather-forecast -start 2021-07-01 -end 2025-12-31
./bin/collector backfill -source weather-observed -start 2021-01-01 -end 2025-12-31
./bin/collector backfill -source ercot-price-archive -start 2020-01-01 -end 2026-12-31
./bin/collector daily      # re-pulls the last 10 days of everything + today's live forecast
```

| Source | Table | Notes |
|---|---|---|
| `eia-region` | `raw.eia_region_hourly` | ERCOT demand (`D`), **ERCOT's day-ahead forecast (`DF`)**, net generation, interchange |
| `eia-fuel` | `raw.eia_fuel_hourly` | Generation by fuel |
| `weather-forecast` | `raw.weather_forecast_hourly` | Forecasts as issued ~1 day (`day1`) and ~2 days (`day2`) ahead; from mid-2021 |
| `weather-observed` | `raw.weather_observed_hourly` | What actually happened (ERA5). **Evaluation only, never a feature** |
| `ercot-price-archive` | `raw.ercot_rt_hub_price` | Real-time hub prices (15-min) from ERCOT's public yearly archive. No account needed |
| `ercot-load`, `ercot-forecast`, `ercot-prices` | `raw.ercot_report_rows` | Needs a free ERCOT API account. Untested so far |

Weather covers one city per ERCOT weather zone (`ref.locations`).

## How "what was known at the time" works

- Raw tables are **append-only and change-only**. A row is stored only when it is
  new or differs from the latest stored version, stamped with `first_seen_at`.
  Re-pulling a window is free, and revisions are kept, not overwritten.
- The state of the data at time T = for each key, the latest row with
  `first_seen_at <= T`.
- `raw.fetch_log` records every request: parameters, HTTP status, row counts,
  errors and the path + SHA-256 of the saved raw response.
- `daily` re-pulls a 10-day lookback, so a missed day fills itself on the next run.

**Limit to report honestly:** history backfilled today is stamped with today's
`first_seen_at`, so it cannot show past revisions of demand data. The weather
features avoid leakage anyway, because `day1`/`day2` are the forecasts as issued
at the time. True as-of snapshots for demand start from the first live `daily` run.

Times are stored in UTC. EIA `period_utc` marks the **end** of the hour, and
Open-Meteo `valid_time_utc` marks the **start**. The dbt layer aligns them.

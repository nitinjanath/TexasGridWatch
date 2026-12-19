#!/bin/bash
# Plan test: "collector recovers from a one-day outage with no missing hours, and all
# data tests pass". Runs on a throwaway copy of the database; the real one is untouched.
#   1. copy the database   2. delete one full day of raw data (as if the collector never ran)
#   3. check the dbt tests catch it   4. run the normal daily job   5. check every test passes
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/opt/postgresql@16/bin:$PATH"
SRC=${PGDATABASE:-gridwatch}; TEST=gridwatch_outage_test
DAY=${1:-$(date -u -v-3d +%Y-%m-%d)}   # default: 3 days ago (inside the 10-day lookback)
NEXT=$(date -u -j -v+1d -f %Y-%m-%d "$DAY" +%Y-%m-%d)

dropdb --if-exists "$TEST"; createdb -T "$SRC" "$TEST"
trap 'dropdb --if-exists "$TEST"' EXIT
psql -q -d "$TEST" -c "
  delete from raw.eia_region_hourly where period_utc > '$DAY 00:00+00' and period_utc <= '$NEXT 00:00+00';
  delete from raw.eia_fuel_hourly   where period_utc > '$DAY 00:00+00' and period_utc <= '$NEXT 00:00+00';
  delete from raw.weather_forecast_hourly where valid_time_utc >= '$DAY 00:00+00' and valid_time_utc < '$NEXT 00:00+00';"
echo "== deleted $DAY; tests should now FAIL"
if (cd dbt && PGDATABASE=$TEST ../.venv/bin/dbt build --quiet >/dev/null 2>&1); then
  echo "UNEXPECTED: tests passed with a day missing"; exit 1; fi
echo "== tests failed as expected; running the daily job"
DATABASE_URL="postgres:///$TEST" ./bin/collector daily >/dev/null
(cd dbt && PGDATABASE=$TEST ../.venv/bin/dbt build --quiet)
n=$(psql -d "$TEST" -At -c "select count(*) from marts.fct_demand_hourly where hour_start_utc >= '$DAY' and hour_start_utc < '$NEXT' and not is_missing")
echo "== PASS: all data tests pass, $n/24 demand hours restored for $DAY"

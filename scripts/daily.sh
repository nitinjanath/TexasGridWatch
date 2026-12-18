#!/bin/bash
# Daily Grid Watch run: collect -> clean/test -> forecast tomorrow -> refresh exports.
# Meant to run once each morning (~9:30 Central) before the ~10:00 issue time the
# model assumes. Safe to re-run: collection is change-only, and only the first
# forecast issued for a day counts as official.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/opt/homebrew/opt/postgresql@16/bin:/usr/local/bin:$PATH"
mkdir -p logs
log="logs/daily_$(date +%Y-%m-%d).log"
exec > >(tee -a "$log") 2>&1

echo "== $(date) Grid Watch daily run"
go build -o bin/collector ./cmd/collector
./bin/collector migrate
./bin/collector daily
(cd dbt && ../.venv/bin/dbt build --quiet)   # fails the run if any data test fails
Rscript models/R/07_forecast_tomorrow.R
psql -d "${PGDATABASE:-gridwatch}" -X -A -t -c "select 'monitor: ' || status || ' (' || scored_days || ' scored days)' from marts.fct_live_monitor"
echo "== $(date) done"

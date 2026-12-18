-- Raw layer: append-only, change-only snapshots.
--
-- Every raw table has a natural key plus `first_seen_at`. A row is inserted
-- only when its values differ from the latest stored version of that key, so
-- re-pulling the same window is cheap and revisions are kept, not overwritten.
-- "What was known at time T" = for each key, the latest row with
-- first_seen_at <= T.

create schema if not exists raw;
create schema if not exists ref;

create table raw.fetch_log (
    fetch_id      bigserial primary key,
    source        text        not null,
    endpoint      text        not null,
    params        jsonb       not null default '{}',
    started_at    timestamptz not null default now(),
    finished_at   timestamptz,
    http_status   int,
    raw_path      text,
    sha256        text,
    rows_received int,
    rows_new      int,
    error         text
);
create index on raw.fetch_log (source, started_at desc);

-- EIA-930 hourly region data for ERCOT (respondent ERCO).
-- series_type: D = demand, DF = day-ahead demand forecast (ERCOT's, as
-- reported to EIA), NG = net generation, TI = total interchange.
-- period_utc is the END of the hour, in UTC (EIA convention).
create table raw.eia_region_hourly (
    respondent    text             not null,
    series_type   text             not null,
    period_utc    timestamptz      not null,
    value_mwh     double precision,
    fetch_id      bigint           not null references raw.fetch_log,
    first_seen_at timestamptz      not null,
    primary key (respondent, series_type, period_utc, first_seen_at)
);

-- EIA-930 hourly net generation by fuel type.
create table raw.eia_fuel_hourly (
    respondent    text             not null,
    fuel_type     text             not null,
    period_utc    timestamptz      not null,
    value_mwh     double precision,
    fetch_id      bigint           not null references raw.fetch_log,
    first_seen_at timestamptz      not null,
    primary key (respondent, fuel_type, period_utc, first_seen_at)
);

-- Weather FORECASTS. These are the only weather values allowed as model
-- features.
--   lead_label = 'day1' / 'day2': from the Open-Meteo previous-runs API, the
--     model run issued ~24h / ~48h before the run that produced 'day0'.
--   lead_label = 'live': pulled from the forecast API by the daily job;
--     first_seen_at is then the real issue (fetch) time.
-- valid_time_utc is the START of the hour (Open-Meteo convention).
create table raw.weather_forecast_hourly (
    location_id            text             not null,
    model                  text             not null,
    lead_label             text             not null,
    valid_time_utc         timestamptz      not null,
    temperature_f          double precision,
    relative_humidity_pct  double precision,
    dew_point_f            double precision,
    apparent_temperature_f double precision,
    wind_speed_mph         double precision,
    cloud_cover_pct        double precision,
    shortwave_wm2          double precision,
    fetch_id               bigint           not null references raw.fetch_log,
    first_seen_at          timestamptz      not null,
    primary key (location_id, model, lead_label, valid_time_utc, first_seen_at)
);

-- Weather that ACTUALLY HAPPENED (ERA5 reanalysis via Open-Meteo archive).
-- For evaluation and the Uri backtest only. Never use as a training feature:
-- it is the leak the plan warns about.
create table raw.weather_observed_hourly (
    location_id            text             not null,
    valid_time_utc         timestamptz      not null,
    temperature_f          double precision,
    relative_humidity_pct  double precision,
    dew_point_f            double precision,
    apparent_temperature_f double precision,
    wind_speed_mph         double precision,
    cloud_cover_pct        double precision,
    shortwave_wm2          double precision,
    fetch_id               bigint           not null references raw.fetch_log,
    first_seen_at          timestamptz      not null,
    primary key (location_id, valid_time_utc, first_seen_at)
);

-- ERCOT public API rows, stored as JSON keyed by each report's natural key.
-- dbt parses these into typed tables.
create table raw.ercot_report_rows (
    report_id     text        not null,
    row_key       text        not null,
    payload       jsonb       not null,
    fetch_id      bigint      not null references raw.fetch_log,
    first_seen_at timestamptz not null,
    primary key (report_id, row_key, first_seen_at)
);

-- One representative city per ERCOT weather zone.
create table ref.locations (
    location_id  text primary key,
    city         text not null,
    weather_zone text not null,
    latitude     double precision not null,
    longitude    double precision not null
);

insert into ref.locations values
    ('houston',       'Houston',       'Coast',         29.7604, -95.3698),
    ('dallas',        'Dallas',        'North Central', 32.7767, -96.7970),
    ('austin',        'Austin',        'South Central', 30.2672, -97.7431),
    ('san_antonio',   'San Antonio',   'South Central', 29.4241, -98.4936),
    ('corpus',        'Corpus Christi','Southern',      27.8006, -97.3964),
    ('tyler',         'Tyler',         'East',          32.3513, -95.3011),
    ('abilene',       'Abilene',       'West',          32.4487, -99.7331),
    ('midland',       'Midland',       'Far West',      31.9973, -102.0779),
    ('wichita_falls', 'Wichita Falls', 'North',         33.9137, -98.4934);

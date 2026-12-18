-- One row for every hour between the first and last EIA hour, so gaps are visible
-- (is_missing) instead of silently absent. Local time is Central (ERCOT's clock).
with bounds as (
    select min(hour_start_utc) as lo, max(hour_start_utc) as hi
    from {{ ref('stg_eia_region_hourly') }}
    where demand_mw is not null
),
spine as (
    select generate_series(lo, hi, interval '1 hour') as hour_start_utc from bounds
)
select
    s.hour_start_utc,
    (s.hour_start_utc at time zone 'America/Chicago')        as hour_start_local,
    (s.hour_start_utc at time zone 'America/Chicago')::date  as local_date,
    extract(hour from s.hour_start_utc at time zone 'America/Chicago')::int as local_hour,
    e.demand_mw,
    e.ercot_forecast_mw,
    e.net_generation_mw,
    e.interchange_mw,
    e.demand_mw is null as is_missing
from spine s
left join {{ ref('stg_eia_region_hourly') }} e using (hour_start_utc)

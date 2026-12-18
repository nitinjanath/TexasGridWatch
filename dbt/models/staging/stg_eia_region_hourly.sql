-- Latest known version of each EIA-930 ERCOT region value, pivoted to one row per hour.
-- EIA periods mark the END of the hour in UTC; hour_start_utc is the start.
with latest as (
    select distinct on (respondent, series_type, period_utc)
        series_type, period_utc, value_mwh
    from {{ source('raw', 'eia_region_hourly') }}
    where respondent = 'ERCO'
    order by respondent, series_type, period_utc, first_seen_at desc
)
select
    period_utc - interval '1 hour'                          as hour_start_utc,
    max(value_mwh) filter (where series_type = 'D')         as demand_mw,
    max(value_mwh) filter (where series_type = 'DF')        as ercot_forecast_mw,
    max(value_mwh) filter (where series_type = 'NG')        as net_generation_mw,
    max(value_mwh) filter (where series_type = 'TI')        as interchange_mw
from latest
group by 1

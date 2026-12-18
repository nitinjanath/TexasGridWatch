-- Latest known generation by fuel, one row per hour and fuel.
select distinct on (fuel_type, period_utc)
    period_utc - interval '1 hour' as hour_start_utc,
    fuel_type,
    value_mwh                      as generation_mw
from {{ source('raw', 'eia_fuel_hourly') }}
where respondent = 'ERCO'
order by fuel_type, period_utc, first_seen_at desc

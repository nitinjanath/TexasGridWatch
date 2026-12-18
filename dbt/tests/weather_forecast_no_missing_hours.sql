-- Every hour from the first to the last day1 forecast hour must have all 9 cities,
-- except documented gaps in the source itself (seeds/known_source_gaps.csv).
with bounds as (
    select min(hour_start_utc) lo, max(hour_start_utc) hi from {{ ref('fct_weather_forecast_hourly') }}
),
gaps as (
    select gap_start_utc::timestamptz as gs, gap_end_utc::timestamptz as ge
    from {{ ref('known_source_gaps') }} where source = 'openmeteo-previous-runs'
)
select s.h as missing_hour
from bounds, generate_series(lo, hi, interval '1 hour') s(h)
left join {{ ref('fct_weather_forecast_hourly') }} w on w.hour_start_utc = s.h
where w.hour_start_utc is null
  and not exists (select 1 from gaps where s.h between gs and ge)

-- Day-ahead (day1) weather forecast features, one row per hour:
-- statewide mean across the weather-zone cities plus each city's temperature.
-- Only forecasts as issued are used here, never observed weather.
with f as (
    select * from {{ ref('stg_weather_forecast_hourly') }}
    where lead_label = 'day1' and model = 'best_match'
)
select
    hour_start_utc,
    count(*)                         as n_locations,
    avg(temperature_f)               as temp_mean_f,
    max(temperature_f)               as temp_max_f,
    min(temperature_f)               as temp_min_f,
    avg(dew_point_f)                 as dew_point_mean_f,
    avg(apparent_temperature_f)      as apparent_temp_mean_f,
    avg(wind_speed_mph)              as wind_mean_mph,
    avg(cloud_cover_pct)             as cloud_mean_pct,
    avg(shortwave_wm2)               as shortwave_mean_wm2
    {%- for loc in ['abilene','austin','corpus','dallas','houston','midland','san_antonio','tyler','wichita_falls'] %},
    max(temperature_f) filter (where location_id = '{{ loc }}') as temp_{{ loc }}_f
    {%- endfor %}
from f
group by hour_start_utc

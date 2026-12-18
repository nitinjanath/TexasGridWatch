-- Actual weather (ERA5). For evaluation and backtests only; never a model feature.
select distinct on (location_id, valid_time_utc)
    location_id,
    valid_time_utc as hour_start_utc,
    temperature_f, relative_humidity_pct, dew_point_f, apparent_temperature_f,
    wind_speed_mph, cloud_cover_pct, shortwave_wm2
from {{ source('raw', 'weather_observed_hourly') }}
order by location_id, valid_time_utc, first_seen_at desc

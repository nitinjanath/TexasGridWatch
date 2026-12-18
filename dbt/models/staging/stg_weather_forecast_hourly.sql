-- Latest stored version of each forecast value.
-- lead_label 'day1' = forecast issued ~1 day before the hour (the day-ahead feature),
-- 'day2' ~2 days before, 'live' = pulled by the daily job (first_seen_at is the issue time).
select distinct on (location_id, model, lead_label, valid_time_utc)
    location_id, model, lead_label,
    valid_time_utc as hour_start_utc,
    temperature_f, relative_humidity_pct, dew_point_f, apparent_temperature_f,
    wind_speed_mph, cloud_cover_pct, shortwave_wm2,
    first_seen_at
from {{ source('raw', 'weather_forecast_hourly') }}
order by location_id, model, lead_label, valid_time_utc, first_seen_at desc

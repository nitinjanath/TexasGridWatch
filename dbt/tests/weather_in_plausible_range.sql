-- Texas temperatures outside -20..125 F or humidity outside 0..100% are bad data.
select location_id, hour_start_utc, lead_label, temperature_f, relative_humidity_pct
from {{ ref('stg_weather_forecast_hourly') }}
where temperature_f not between -20 and 125
   or relative_humidity_pct not between 0 and 100

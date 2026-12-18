-- ERCOT demand has stayed between ~20 GW and ~100 GW. Values outside are bad data.
select hour_start_utc, demand_mw, ercot_forecast_mw
from {{ ref('fct_demand_hourly') }}
where demand_mw not between 20000 and 100000
   or ercot_forecast_mw not between 20000 and 100000

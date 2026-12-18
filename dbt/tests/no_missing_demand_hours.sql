-- Fails for each hour with no demand value.
select hour_start_utc from {{ ref('fct_demand_hourly') }} where is_missing

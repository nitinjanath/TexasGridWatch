-- Hour-to-hour swings above 12 GW are almost always data errors, not real load changes.
select hour_start_utc, demand_mw, prev_mw
from (
    select hour_start_utc, demand_mw,
           lag(demand_mw) over (order by hour_start_utc) as prev_mw
    from {{ ref('fct_demand_hourly') }}
) x
where abs(demand_mw - prev_mw) > 12000

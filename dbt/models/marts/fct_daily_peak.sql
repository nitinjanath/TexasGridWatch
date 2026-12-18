-- Daily peak demand (Central local date) and ERCOT's forecast for the same day.
with ranked as (
    select *,
        row_number() over (partition by local_date order by demand_mw desc nulls last) as rn
    from {{ ref('fct_demand_hourly') }}
)
select
    local_date,
    count(*)                                         as n_hours,       -- 23/25 on DST change days
    count(*) filter (where is_missing)               as n_missing,
    max(demand_mw)                                   as peak_mw,
    max(local_hour) filter (where rn = 1)            as peak_local_hour,
    max(ercot_forecast_mw)                           as ercot_forecast_peak_mw,
    max(ercot_forecast_mw) filter (where rn = 1)     as ercot_forecast_at_peak_hour_mw
from ranked
group by local_date

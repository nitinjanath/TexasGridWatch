-- Fails for each hour with no demand value, except documented source gaps
-- (seeds/known_source_gaps.csv).
select d.hour_start_utc
from {{ ref('fct_demand_hourly') }} d
where d.is_missing
  and not exists (
      select 1 from {{ ref('known_source_gaps') }} g
      where g.source = 'eia-region'
        and d.hour_start_utc between g.gap_start_utc::timestamptz and g.gap_end_utc::timestamptz)

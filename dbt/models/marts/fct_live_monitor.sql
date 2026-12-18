-- Drift check over the last 28 scored live days (plan: "flag when recent errors rise
-- and retraining is needed"). Thresholds come from the 2026 holdout backtest:
-- Grid Watch MAE 1,944 MW, 80% range coverage 81%.
with recent as (
    select * from {{ ref('fct_live_scores') }}
    where actual_mw is not null
    order by local_date desc
    limit 28
)
select
    count(*)                                                as scored_days,
    min(local_date)                                         as from_date,
    max(local_date)                                         as to_date,
    avg(abs(grid_watch_error_mw))                           as grid_watch_mae_mw,
    avg(abs(ercot_error_mw))                                as ercot_mae_mw,
    avg(case when in_range then 1.0 else 0.0 end)           as range_coverage,
    case
        when count(*) < 14 then 'warming up (fewer than 14 scored days)'
        when avg(abs(grid_watch_error_mw)) > 1.5 * 1944 then 'DRIFT: error 50% above backtest; retrain and investigate'
        when avg(case when in_range then 1.0 else 0.0 end) < 0.65 then 'DRIFT: ranges too narrow; check calibration'
        else 'ok'
    end                                                     as status
from recent

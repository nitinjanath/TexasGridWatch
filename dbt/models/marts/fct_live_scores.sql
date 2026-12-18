-- Official live forecasts (first issued for each day) next to what happened.
-- Days still in the future have null actuals.
select
    f.target_date                              as local_date,
    f.issued_at,
    f.model_version,
    f.peak_mw                                  as grid_watch_mw,
    f.range_low_mw,
    f.range_high_mw,
    f.stress_chance,
    f.risk_level,
    p.peak_mw                                  as actual_mw,
    p.ercot_forecast_peak_mw                   as ercot_mw,
    f.peak_mw - p.peak_mw                      as grid_watch_error_mw,
    p.ercot_forecast_peak_mw - p.peak_mw       as ercot_error_mw,
    case when p.peak_mw is null then null
         else p.peak_mw between f.range_low_mw and f.range_high_mw end as in_range,
    pr.is_stress                               as was_stress,
    pr.max_hourly_price_usd_mwh
from {{ source('forecasts', 'official') }} f
left join {{ ref('fct_daily_peak') }} p
       on p.local_date = f.target_date and p.n_hours >= 23
left join {{ ref('fct_daily_prices') }} pr on pr.local_date = f.target_date

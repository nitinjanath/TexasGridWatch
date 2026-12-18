-- Daily real-time price summary at the ERCOT hub average (HB_HUBAVG) and stress labels.
-- A "stress day" has at least one hour whose average real-time hub price is >= $500/MWh
-- (about 10x a normal price). ERCOT's scarcity adders push prices up when reserves run
-- thin, so price spikes are a public, consistent proxy for a tight grid. The $1,000
-- label is kept for sensitivity checks.
with hourly as (
    select delivery_date, delivery_hour, repeated_hour, avg(price_usd_mwh) as price
    from {{ ref('stg_ercot_rt_hub_price') }}
    where settlement_point = 'HB_HUBAVG'
    group by 1, 2, 3
)
select
    delivery_date                                      as local_date,
    count(*)                                           as n_hours,
    avg(price)                                         as avg_price_usd_mwh,
    max(price)                                         as max_hourly_price_usd_mwh,
    count(*) filter (where price >= 500)               as hours_ge_500,
    max(price) >= 500                                  as is_stress,
    max(price) >= 1000                                 as is_stress_1000
from hourly
group by delivery_date

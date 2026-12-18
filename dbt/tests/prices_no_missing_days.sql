-- Every day between the first and last price day must be present.
with b as (select min(local_date) lo, max(local_date) hi from {{ ref('fct_daily_prices') }})
select d::date as missing_day
from b, generate_series(lo, hi, interval '1 day') d
where not exists (select 1 from {{ ref('fct_daily_prices') }} p where p.local_date = d::date)

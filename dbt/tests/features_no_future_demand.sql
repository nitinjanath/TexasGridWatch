-- Guard against leakage: lagged demand features must equal the peak from D-2 / D-7,
-- never from D-1 or D itself.
select f.local_date
from {{ ref('fct_daily_features') }} f
join {{ ref('fct_daily_peak') }} d2 on d2.local_date = f.local_date - 2
join {{ ref('fct_daily_peak') }} d7 on d7.local_date = f.local_date - 7
where f.peak_lag2_mw is distinct from d2.peak_mw
   or f.peak_lag7_mw is distinct from d7.peak_mw

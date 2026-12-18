-- Every date up to the last actual must have its peak; only future dates may be null.
select local_date
from {{ ref('fct_daily_features') }}
where peak_mw is null
  and local_date <= (select max(local_date) from {{ ref('fct_daily_peak') }})

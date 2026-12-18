-- Latest version of each 15-minute real-time hub price.
-- delivery_date is ERCOT's operating day (Central); delivery_hour is hour-ending 1..24.
select distinct on (settlement_point, delivery_date, delivery_hour, delivery_interval, repeated_hour)
    settlement_point, delivery_date, delivery_hour, delivery_interval, repeated_hour, price_usd_mwh
from {{ source('raw', 'ercot_rt_hub_price') }}
order by settlement_point, delivery_date, delivery_hour, delivery_interval, repeated_hour, first_seen_at desc

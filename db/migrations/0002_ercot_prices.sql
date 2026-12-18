-- ERCOT real-time settlement point prices for trading hubs (HB_*), 15-minute
-- intervals, from the public yearly archive "Historical RTM Load Zone and Hub
-- Prices" (report type 13061). No account needed. Used to label price-spike
-- (stress) days.
-- delivery_hour is hour-ending 1..24 in Central Prevailing Time; repeated_hour
-- marks the second 1 AM on the fall-back DST day.
create table raw.ercot_rt_hub_price (
    delivery_date    date             not null,
    delivery_hour    smallint         not null,
    delivery_interval smallint        not null,
    repeated_hour    boolean          not null,
    settlement_point text             not null,
    price_usd_mwh    double precision,
    fetch_id         bigint           not null references raw.fetch_log,
    first_seen_at    timestamptz      not null,
    primary key (settlement_point, delivery_date, delivery_hour, delivery_interval, repeated_hour, first_seen_at)
);

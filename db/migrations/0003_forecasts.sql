-- Live forecasts, saved before the day they forecast, never changed afterwards.
create schema if not exists forecasts;

create table forecasts.daily_forecast (
    forecast_id    bigserial primary key,
    target_date    date             not null,   -- Central local date being forecast
    issued_at      timestamptz      not null default now(),
    model_version  text             not null,
    peak_mw        double precision not null,   -- Grid Watch (GAM + xgboost average)
    gam_mw         double precision,
    xgboost_mw     double precision,
    range_low_mw   double precision not null,   -- adaptive 80% range
    range_high_mw  double precision not null,
    range_size     double precision,            -- expected relative error size used for the range
    stress_chance  double precision not null,   -- chance of any hour >= $500/MWh
    risk_level     text             not null,
    inputs         jsonb            not null default '{}',
    -- Must be issued before the target day starts (midnight Central).
    constraint issued_before_target_day
        check (issued_at < (target_date::timestamp at time zone 'America/Chicago'))
);
create index on forecasts.daily_forecast (target_date, issued_at);

-- Forecasts are a public record: block edits and deletes.
create function forecasts.reject_change() returns trigger language plpgsql as $$
begin
    raise exception 'forecasts.daily_forecast is append-only (% blocked)', tg_op;
end $$;

create trigger daily_forecast_append_only
    before update or delete on forecasts.daily_forecast
    for each row execute function forecasts.reject_change();

-- The official forecast for a day is the FIRST one issued for it.
create view forecasts.official as
select distinct on (target_date) *
from forecasts.daily_forecast
order by target_date, issued_at;

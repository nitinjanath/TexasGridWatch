-- One row per Central local date: the target (actual peak) plus only features that
-- would have been known when a day-ahead forecast is issued.
--
-- Rows run through the last date with a day-ahead weather forecast, so tomorrow has a
-- row (peak_mw is null until it happens) that the live forecast can use.
--
-- Assumed issue time: ~10:00 Central on the day before (D-1). So:
--   * Weather = day1 forecasts (issued ~1 day before each hour), never observed weather.
--   * Demand  = complete days up to D-2. Day D-1 is still in progress at issue time
--               and EIA posts hourly data with a delay, so D-1 is excluded on purpose.
--   * ERCOT's day-ahead forecast for D is published before D, so it is a legal
--     feature. Using it turns the model into "ERCOT + correction"; your choice.
with peaks as (
    select * from {{ ref('fct_daily_peak') }}
),
weather_hourly as (
    select w.*,
        (w.hour_start_utc at time zone 'America/Chicago')::date as local_date,
        extract(hour from w.hour_start_utc at time zone 'America/Chicago')::int as local_hour
    from {{ ref('fct_weather_forecast_hourly') }} w
),
weather_daily as (
    select
        local_date,
        count(*)                                   as n_weather_hours,
        max(temp_mean_f)                           as wx_temp_max_f,
        min(temp_mean_f)                           as wx_temp_min_f,
        avg(temp_mean_f)                           as wx_temp_mean_f,
        max(apparent_temp_mean_f)                  as wx_apparent_temp_max_f,
        min(apparent_temp_mean_f)                  as wx_apparent_temp_min_f,
        avg(dew_point_mean_f)                      as wx_dew_point_mean_f,
        avg(wind_mean_mph)                         as wx_wind_mean_mph,
        avg(cloud_mean_pct)                        as wx_cloud_mean_pct,
        sum(shortwave_mean_wm2) / 1000.0           as wx_solar_kwh_m2,
        max(temp_mean_f) filter (where local_hour = 17) as wx_temp_5pm_f,
        max(temp_mean_f) filter (where local_hour = 7)  as wx_temp_7am_f
        {%- for loc in ['abilene','austin','corpus','dallas','houston','midland','san_antonio','tyler','wichita_falls'] %},
        max(temp_{{ loc }}_f) as wx_{{ loc }}_max_f,
        min(temp_{{ loc }}_f) as wx_{{ loc }}_min_f
        {%- endfor %}
    from weather_hourly
    group by local_date
),
days as (
    -- every date from the first actual through the last forecast date
    select g::date as local_date,
           pk.n_hours, pk.n_missing, pk.peak_mw, pk.peak_local_hour, pk.ercot_forecast_peak_mw
    from generate_series(
            (select min(local_date) from peaks),
            greatest((select max(local_date) from peaks), (select max(local_date) from weather_daily)),
            interval '1 day') g
    left join peaks pk on pk.local_date = g::date
),
holidays as (
    select observed_date::date as local_date,
           string_agg(holiday_name, ' / ') as holiday_name,
           bool_or(major)                  as is_major_holiday
    from {{ ref('holidays') }}
    group by 1
),
base as (
    select
        p.local_date,
        extract(year from p.local_date)::int        as year,
        extract(month from p.local_date)::int       as month,
        extract(doy from p.local_date)::int         as day_of_year,
        extract(isodow from p.local_date)::int      as day_of_week,     -- 1 = Monday
        extract(isodow from p.local_date) in (6, 7) as is_weekend,
        h.local_date is not null                    as is_holiday,
        coalesce(h.is_major_holiday, false)         as is_major_holiday,
        h.holiday_name,

        -- target and ERCOT's forecast (comparison, optional feature)
        p.peak_mw,
        p.peak_local_hour,
        p.ercot_forecast_peak_mw,

        -- recent demand known at issue time (D-2 and earlier)
        lag2.peak_mw                                as peak_lag2_mw,
        lag7.peak_mw                                as peak_lag7_mw,
        (select avg(x.peak_mw) from peaks x
          where x.local_date between p.local_date - 8 and p.local_date - 2) as peak_mean_lag2_8_mw,
        -- Trailing one-year average peak (D-366 .. D-2): the grid's current size, with
        -- seasons averaged out. Null until 300+ days of history exist.
        (select case when count(*) >= 300 then avg(x.peak_mw) end from peaks x
          where x.local_date between p.local_date - 366 and p.local_date - 2) as peak_trailing365_mw,

        -- data quality
        p.n_hours,
        p.n_missing
    from days p
    left join peaks lag2 on lag2.local_date = p.local_date - 2
    left join peaks lag7 on lag7.local_date = p.local_date - 7
    left join holidays h on h.local_date = p.local_date
)
select
    *,
    coalesce(n_weather_hours, 0) >= 23 as has_weather_forecast
from base
left join weather_daily using (local_date)

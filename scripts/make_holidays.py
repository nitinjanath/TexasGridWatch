"""Write dbt/seeds/holidays.csv: US federal holidays plus Texas-relevant days, 2021-2028.

Rule-based, so it can be regenerated each year (python3 scripts/make_holidays.py).
`observed_date` is the weekday the day is actually taken off when a fixed-date
holiday lands on a weekend. `major` marks days that usually move ERCOT load noticeably.
"""
import csv
import datetime as dt

def nth_weekday(year, month, weekday, n):
    """n-th weekday (Mon=0) of a month; n=-1 means the last one."""
    if n > 0:
        d = dt.date(year, month, 1)
        d += dt.timedelta((weekday - d.weekday()) % 7)
        return d + dt.timedelta(weeks=n - 1)
    d = dt.date(year + (month == 12), month % 12 + 1, 1) - dt.timedelta(1)
    return d - dt.timedelta((d.weekday() - weekday) % 7)

def observed(d):
    return d - dt.timedelta(1) if d.weekday() == 5 else d + dt.timedelta(1) if d.weekday() == 6 else d

rows = []
for y in range(2021, 2029):
    thanksgiving = nth_weekday(y, 11, 3, 4)
    days = [
        ("New Year's Day",     dt.date(y, 1, 1),            True,  True),
        ("MLK Day",            nth_weekday(y, 1, 0, 3),     False, False),
        ("Presidents Day",     nth_weekday(y, 2, 0, 3),     False, False),
        ("Memorial Day",       nth_weekday(y, 5, 0, -1),    True,  False),
        ("Juneteenth",         dt.date(y, 6, 19),           False, True),
        ("Independence Day",   dt.date(y, 7, 4),            True,  True),
        ("Labor Day",          nth_weekday(y, 9, 0, 1),     True,  False),
        ("Veterans Day",       dt.date(y, 11, 11),          False, True),
        ("Thanksgiving",       thanksgiving,                True,  False),
        ("Day after Thanksgiving", thanksgiving + dt.timedelta(1), True, False),
        ("Christmas Eve",      dt.date(y, 12, 24),          True,  False),
        ("Christmas Day",      dt.date(y, 12, 25),          True,  True),
        ("New Year's Eve",     dt.date(y, 12, 31),          True,  False),
    ]
    for name, d, major, fixed in days:
        rows.append((d.isoformat(), (observed(d) if fixed else d).isoformat(), name, major))

with open("dbt/seeds/holidays.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["holiday_date", "observed_date", "holiday_name", "major"])
    w.writerows(sorted(rows))
print(len(rows), "holidays written")

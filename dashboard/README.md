# Grid Watch dashboard (Tableau Public)

Tableau Public cannot connect to PostgreSQL, so the workbook reads the CSVs in
`dashboard/data/`. Regenerate them after re-running the models:

```sh
Rscript models/R/05_export_tableau.R
```

Then in Tableau: **Data > Refresh All Extracts**, and **File > Save to Tableau Public**.
Everything on Tableau Public is visible to anyone. These files contain only public data.

## Files

| File | One row per | Use for |
|---|---|---|
| `daily_history.csv` | day (2023-2025) | Everything daily: errors, ranges, stress, "which was closer" |
| `daily_history_long.csv` | day x series (Actual / ERCOT / Grid Watch) | The main line chart |
| `accuracy.csv` | forecast x group x period | Accuracy bar charts (MAE, bias) |
| `range_coverage_2025.csv` | method x group | "Are the ranges honest?" |
| `stress_reliability.csv` | probability bin | Reliability plot for stress risk |
| `temperature_curves.csv` | curve x temperature | How demand bends on hot and cold days (GAM) |

All forecasts are out of sample: 2023-2024 from quarterly refits, 2025 from the frozen
model scored once. 80% ranges exist for 2025 only. `grid_watch` is empty on 27 days
with no archived weather forecast (mostly 2023-12-30 to 2024-01-19).

## Suggested sheets

Your plan's test: a friend can open the link and explain tomorrow's forecast in under
a minute. So lead with one clear chart and keep the rest a click away.

1. **Forecast vs actual** (`daily_history_long`): line chart, `local_date` (continuous
   day) on Columns, `peak_mw` on Rows, `series` on Color. Actual = dark, ERCOT and Grid
   Watch = two distinct colors. Add a date-range filter defaulting to the last 90 days.
2. **80% range band** (`daily_history`, 2025): dual axis with `range_low_mw` and
   `range_high_mw` as an area band, `peak_mw` as dots colored by `in_range`.
3. **Who was closer** (`daily_history`): bar of count of days by `closer`, split by
   `season` and `day_type`. Make the normal vs extreme split obvious (plan rule).
4. **Accuracy** (`accuracy`): bars of `mae_mw` by `forecast`, filtered to
   `period = "2025 test"`, with `group` as a filter (all days / extreme / season).
5. **Stress risk** (`daily_history`): bar of `stress_chance` by day, with `is_stress`
   days marked. Next to it, the reliability plot from `stress_reliability`:
   `mean_predicted_pct` on X, `observed_pct` on Y, size = `days`, plus a 45-degree
   reference line (a calculated field equal to `[mean_predicted_pct]`).
6. **Temperature effect** (`temperature_curves`): `temp_f` vs `effect`, one line per
   `term` (forecast high vs forecast low). Shows demand curving up on hot afternoons
   and cold mornings.

Suggested risk labels already in the data: `risk_level` = Low (< 5%), Moderate
(5-20%), Elevated (>= 20%). Above ~35% the model is overconfident, so don't show
higher numbers as precise odds.

## Required text on the dashboard

> Grid Watch is an independent student project and is not affiliated with ERCOT.
> Forecasts are estimates and must not be used for emergency or safety decisions.
> Data: U.S. EIA Hourly Electric Grid Monitor, ERCOT public price archives, Open-Meteo.

Do not use ERCOT's logo. Before publishing, read each source's terms (EIA, ERCOT,
Open-Meteo: attribution is required, CC BY 4.0).

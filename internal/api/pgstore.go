package api

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// PGStore reads forecasts.official and the dbt marts.
type PGStore struct{ Pool *pgxpool.Pool }

const forecastCols = `to_char(target_date, 'YYYY-MM-DD'), issued_at, model_version, round(peak_mw)::float8,
	round(range_low_mw)::float8, round(range_high_mw)::float8, round(stress_chance::numeric, 4)::float8, risk_level, inputs`

func scanForecast(row pgx.Row) (Forecast, error) {
	var f Forecast
	err := row.Scan(&f.TargetDate, &f.IssuedAt, &f.ModelVersion, &f.PeakMW, &f.RangeLowMW,
		&f.RangeHighMW, &f.StressChance, &f.RiskLevel, &f.Inputs)
	if errors.Is(err, pgx.ErrNoRows) {
		return f, ErrNotFound
	}
	return f, err
}

func (s PGStore) LatestForecast(ctx context.Context) (Forecast, error) {
	return scanForecast(s.Pool.QueryRow(ctx,
		`select `+forecastCols+` from forecasts.official order by target_date desc limit 1`))
}

func (s PGStore) ForecastFor(ctx context.Context, date time.Time) (Forecast, error) {
	return scanForecast(s.Pool.QueryRow(ctx,
		`select `+forecastCols+` from forecasts.official where target_date = $1`, date.Format("2006-01-02")))
}

func (s PGStore) Scores(ctx context.Context, from, to time.Time) ([]Score, error) {
	rows, err := s.Pool.Query(ctx, `
		select to_char(local_date, 'YYYY-MM-DD'), round(grid_watch_mw)::float8, round(range_low_mw)::float8,
		       round(range_high_mw)::float8, actual_mw, ercot_mw, round(grid_watch_error_mw)::float8,
		       ercot_error_mw, in_range, round(stress_chance::numeric, 4)::float8, was_stress
		from marts.fct_live_scores
		where local_date between $1 and $2
		order by local_date`, from.Format("2006-01-02"), to.Format("2006-01-02"))
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (Score, error) {
		var s Score
		err := r.Scan(&s.Date, &s.GridWatchMW, &s.RangeLowMW, &s.RangeHighMW, &s.ActualMW, &s.ERCOTMW,
			&s.GridWatchErrorMW, &s.ERCOTErrorMW, &s.InRange, &s.StressChance, &s.WasStress)
		return s, err
	})
}

func (s PGStore) Status(ctx context.Context) (Status, error) {
	var st Status
	err := s.Pool.QueryRow(ctx, `
		select scored_days, to_char(from_date, 'YYYY-MM-DD'), to_char(to_date, 'YYYY-MM-DD'),
		       grid_watch_mae_mw, ercot_mae_mw, range_coverage, status
		from marts.fct_live_monitor`).Scan(&st.ScoredDays, &st.From, &st.To,
		&st.GridWatchMAEMW, &st.ERCOTMAEMW, &st.RangeCoverage, &st.Status)
	return st, err
}

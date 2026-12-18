// Package weather pulls hourly weather for the ref.locations cities from Open-Meteo.
//
// Three kinds of pull, kept separate on purpose:
//   - Previous runs (historical forecasts as issued ~1 and ~2 days ahead): model features.
//   - Live forecast (pulled daily; fetch time = issue time): model features going forward.
//   - Archive (ERA5, what actually happened): evaluation only, never a feature.
package weather

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"maps"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/nitinjanath/TexasGridWatch/internal/fetch"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
)

const (
	previousRunsURL = "https://previous-runs-api.open-meteo.com/v1/forecast"
	forecastURL     = "https://api.open-meteo.com/v1/forecast"
	archiveURL      = "https://archive-api.open-meteo.com/v1/archive"
	model           = "best_match"
)

// Open-Meteo variable name -> our column, in column order.
var variables = []struct{ api, col string }{
	{"temperature_2m", "temperature_f"},
	{"relative_humidity_2m", "relative_humidity_pct"},
	{"dew_point_2m", "dew_point_f"},
	{"apparent_temperature", "apparent_temperature_f"},
	{"wind_speed_10m", "wind_speed_mph"},
	{"cloud_cover", "cloud_cover_pct"},
	{"shortwave_radiation", "shortwave_wm2"},
}

func valueCols() []string {
	out := make([]string, len(variables))
	for i, v := range variables {
		out[i] = v.col
	}
	return out
}

var forecastTable = store.Table{Name: "raw.weather_forecast_hourly",
	KeyCols: []string{"location_id", "model", "lead_label", "valid_time_utc"}, ValueCols: valueCols()}

var observedTable = store.Table{Name: "raw.weather_observed_hourly",
	KeyCols: []string{"location_id", "valid_time_utc"}, ValueCols: valueCols()}

type Location struct {
	ID       string
	Lat, Lon float64
}

type Collector struct {
	Store *store.Store
	Fetch *fetch.Client
}

func (c *Collector) Locations(ctx context.Context) ([]Location, error) {
	rows, err := c.Store.Pool.Query(ctx, `select location_id, latitude, longitude from ref.locations order by location_id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Location
	for rows.Next() {
		var l Location
		if err := rows.Scan(&l.ID, &l.Lat, &l.Lon); err != nil {
			return nil, err
		}
		out = append(out, l)
	}
	return out, rows.Err()
}

// PreviousRuns stores the forecasts issued ~1 and ~2 days before each hour in [start, end] dates.
// Open-Meteo only has these from roughly mid-2021 onward.
func (c *Collector) PreviousRuns(ctx context.Context, start, end time.Time, chunkDays int) error {
	suffixes := map[string]string{"day1": "_previous_day1", "day2": "_previous_day2"}
	return c.chunked(ctx, "openmeteo-previous-runs", previousRunsURL, start, end, chunkDays, suffixes, forecastTable)
}

// Live stores the current forecast for today through 2 days out, tagged lead_label='live'.
// first_seen_at (the fetch time) is the true issue time.
func (c *Collector) Live(ctx context.Context) error {
	locs, err := c.Locations(ctx)
	if err != nil {
		return err
	}
	q := baseQuery(locs, map[string]string{"live": ""})
	q.Set("forecast_days", "3")
	return c.pull(ctx, "openmeteo-forecast", forecastURL, q, locs, map[string]string{"live": ""}, forecastTable)
}

// Observed stores ERA5 reanalysis (actual weather). Evaluation only.
func (c *Collector) Observed(ctx context.Context, start, end time.Time, chunkDays int) error {
	return c.chunked(ctx, "openmeteo-archive", archiveURL, start, end, chunkDays, map[string]string{"": ""}, observedTable)
}

func (c *Collector) chunked(ctx context.Context, source, endpoint string, start, end time.Time, chunkDays int,
	suffixes map[string]string, table store.Table) error {
	locs, err := c.Locations(ctx)
	if err != nil {
		return err
	}
	for from := start; !from.After(end); from = from.AddDate(0, 0, chunkDays) {
		to := from.AddDate(0, 0, chunkDays-1)
		if to.After(end) {
			to = end
		}
		q := baseQuery(locs, suffixes)
		q.Set("start_date", from.Format("2006-01-02"))
		q.Set("end_date", to.Format("2006-01-02"))
		if err := c.pull(ctx, source, endpoint, q, locs, suffixes, table); err != nil {
			return fmt.Errorf("%s %s..%s: %w", source, from.Format("2006-01-02"), to.Format("2006-01-02"), err)
		}
	}
	return nil
}

func baseQuery(locs []Location, suffixes map[string]string) url.Values {
	var lats, lons, hourly []string
	for _, l := range locs {
		lats = append(lats, fmt.Sprint(l.Lat))
		lons = append(lons, fmt.Sprint(l.Lon))
	}
	for _, sfx := range sortedValues(suffixes) {
		for _, v := range variables {
			hourly = append(hourly, v.api+sfx)
		}
	}
	q := url.Values{}
	q.Set("latitude", strings.Join(lats, ","))
	q.Set("longitude", strings.Join(lons, ","))
	q.Set("hourly", strings.Join(hourly, ","))
	q.Set("timezone", "GMT")
	q.Set("temperature_unit", "fahrenheit")
	q.Set("wind_speed_unit", "mph")
	return q
}

type locResponse struct {
	Hourly map[string]json.RawMessage `json:"hourly"`
}

func (c *Collector) pull(ctx context.Context, source, endpoint string, q url.Values, locs []Location,
	suffixes map[string]string, table store.Table) error {
	params := map[string]string{"start_date": q.Get("start_date"), "end_date": q.Get("end_date"), "hourly": q.Get("hourly")}
	f, err := c.Store.StartFetch(ctx, source, endpoint, params)
	if err != nil {
		return err
	}
	res := store.FetchResult{}
	defer func() { c.Store.FinishFetch(ctx, f, res) }()

	resp, err := c.Fetch.Get(ctx, source, endpoint+"?"+q.Encode(), nil)
	if resp != nil {
		res.HTTPStatus, res.RawPath, res.SHA256 = resp.Status, resp.RawPath, resp.SHA256
	}
	if err != nil {
		res.Err = err
		return err
	}
	// One location -> object; several -> array, in request order.
	var perLoc []locResponse
	if len(locs) == 1 {
		var one locResponse
		err = json.Unmarshal(resp.Body, &one)
		perLoc = []locResponse{one}
	} else {
		err = json.Unmarshal(resp.Body, &perLoc)
	}
	if err != nil || len(perLoc) != len(locs) {
		res.Err = fmt.Errorf("decode: got %d locations, want %d (%v)", len(perLoc), len(locs), err)
		return res.Err
	}

	var rows [][]any
	for i, lr := range perLoc {
		var times []string
		if err := json.Unmarshal(lr.Hourly["time"], &times); err != nil {
			res.Err = fmt.Errorf("decode time: %w", err)
			return res.Err
		}
		for label, sfx := range suffixes {
			series := make([][]*float64, len(variables))
			for j, v := range variables {
				if err := json.Unmarshal(lr.Hourly[v.api+sfx], &series[j]); err != nil {
					res.Err = fmt.Errorf("decode %s: %w", v.api+sfx, err)
					return res.Err
				}
			}
			for k, ts := range times {
				t, err := time.Parse("2006-01-02T15:04", ts)
				if err != nil {
					res.Err = err
					return err
				}
				vals := make([]any, len(variables))
				allNull := true
				for j := range variables {
					if k < len(series[j]) && series[j][k] != nil {
						vals[j] = *series[j][k]
						allNull = false
					}
				}
				if allNull {
					continue // e.g. before previous-runs history begins
				}
				var row []any
				if table.Name == forecastTable.Name {
					row = []any{locs[i].ID, model, label, t}
				} else {
					row = []any{locs[i].ID, t}
				}
				rows = append(rows, append(row, vals...))
			}
		}
	}
	res.RowsReceived = len(rows)
	res.RowsNew, res.Err = c.Store.InsertChanged(ctx, table, f, rows)
	log.Printf("%s %s..%s: %d rows, %d new", source, q.Get("start_date"), q.Get("end_date"), res.RowsReceived, res.RowsNew)
	return res.Err
}

// sortedValues returns m's values ordered by key, for a deterministic request URL.
func sortedValues(m map[string]string) []string {
	var out []string
	for _, k := range slices.Sorted(maps.Keys(m)) {
		out = append(out, m[k])
	}
	return out
}

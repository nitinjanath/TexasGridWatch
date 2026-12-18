// Package eia pulls ERCOT hourly data from the EIA-930 Hourly Electric Grid Monitor (API v2).
package eia

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/nitinjanath/TexasGridWatch/internal/fetch"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
)

const (
	baseURL    = "https://api.eia.gov/v2/electricity/rto/"
	respondent = "ERCO"
	pageSize   = 5000 // EIA's max rows per request
)

// Dataset is one EIA-930 route and the raw table it lands in.
type Dataset struct {
	Source   string // fetch_log source name
	Route    string // e.g. region-data
	CatField string // JSON field holding the series category
	Table    store.Table
}

var Region = Dataset{
	Source: "eia-region", Route: "region-data", CatField: "type",
	Table: store.Table{Name: "raw.eia_region_hourly",
		KeyCols: []string{"respondent", "series_type", "period_utc"}, ValueCols: []string{"value_mwh"}},
}

var Fuel = Dataset{
	Source: "eia-fuel", Route: "fuel-type-data", CatField: "fueltype",
	Table: store.Table{Name: "raw.eia_fuel_hourly",
		KeyCols: []string{"respondent", "fuel_type", "period_utc"}, ValueCols: []string{"value_mwh"}},
}

type Collector struct {
	Store  *store.Store
	Fetch  *fetch.Client
	APIKey string
}

// Collect pulls [start, end] (UTC hours, inclusive) in chunks of chunkDays.
func (c *Collector) Collect(ctx context.Context, ds Dataset, start, end time.Time, chunkDays int) error {
	if c.APIKey == "DEMO_KEY" {
		log.Printf("eia: using DEMO_KEY (heavily rate-limited); set EIA_API_KEY in .env")
	}
	for from := start; !from.After(end); from = from.AddDate(0, 0, chunkDays) {
		to := from.AddDate(0, 0, chunkDays).Add(-time.Hour)
		if to.After(end) {
			to = end
		}
		for offset := 0; ; offset += pageSize {
			total, err := c.page(ctx, ds, from, to, offset)
			if err != nil {
				return err
			}
			if offset+pageSize >= total {
				break
			}
		}
	}
	return nil
}

type apiResponse struct {
	Response struct {
		Total json.RawMessage  `json:"total"`
		Data  []map[string]any `json:"data"`
	} `json:"response"`
	Error string `json:"error"`
}

func (c *Collector) page(ctx context.Context, ds Dataset, from, to time.Time, offset int) (int, error) {
	params := map[string]string{
		"route": ds.Route, "start": hourStr(from), "end": hourStr(to), "offset": strconv.Itoa(offset),
	}
	f, err := c.Store.StartFetch(ctx, ds.Source, baseURL+ds.Route, params)
	if err != nil {
		return 0, err
	}
	res := store.FetchResult{}
	defer func() { c.Store.FinishFetch(ctx, f, res) }()

	q := url.Values{}
	q.Set("api_key", c.APIKey)
	q.Set("frequency", "hourly")
	q.Set("data[0]", "value")
	q.Set("facets[respondent][]", respondent)
	q.Set("start", hourStr(from))
	q.Set("end", hourStr(to))
	q.Set("sort[0][column]", "period")
	q.Set("sort[0][direction]", "asc")
	q.Set("offset", strconv.Itoa(offset))
	q.Set("length", strconv.Itoa(pageSize))

	resp, err := c.Fetch.Get(ctx, ds.Source, baseURL+ds.Route+"/data/?"+q.Encode(), nil)
	if resp != nil {
		res.HTTPStatus, res.RawPath, res.SHA256 = resp.Status, resp.RawPath, resp.SHA256
	}
	if err != nil {
		res.Err = c.redact(err)
		return 0, res.Err
	}
	var body apiResponse
	if err := json.Unmarshal(resp.Body, &body); err != nil {
		res.Err = fmt.Errorf("decode: %w", err)
		return 0, res.Err
	}
	if body.Error != "" {
		res.Err = errors.New(body.Error)
		return 0, res.Err
	}
	total, err := strconv.Atoi(strings.Trim(string(body.Response.Total), `"`))
	if err != nil {
		res.Err = fmt.Errorf("bad total %q", body.Response.Total)
		return 0, res.Err
	}

	rows := make([][]any, 0, len(body.Response.Data))
	for _, d := range body.Response.Data {
		period, err := time.Parse("2006-01-02T15", str(d["period"]))
		if err != nil {
			res.Err = fmt.Errorf("bad period %v", d["period"])
			return 0, res.Err
		}
		rows = append(rows, []any{str(d["respondent"]), str(d[ds.CatField]), period, num(d["value"])})
	}
	res.RowsReceived = len(rows)
	res.RowsNew, res.Err = c.Store.InsertChanged(ctx, ds.Table, f, rows)
	log.Printf("%s %s..%s offset=%d: %d rows, %d new", ds.Source, hourStr(from), hourStr(to), offset, res.RowsReceived, res.RowsNew)
	return total, res.Err
}

func (c *Collector) redact(err error) error {
	return errors.New(strings.ReplaceAll(err.Error(), c.APIKey, "***"))
}

func hourStr(t time.Time) string { return t.UTC().Format("2006-01-02T15") }

func str(v any) string {
	s, _ := v.(string)
	return s
}

// num parses EIA's string-or-number values; missing values become NULL.
func num(v any) *float64 {
	switch x := v.(type) {
	case float64:
		return &x
	case string:
		if f, err := strconv.ParseFloat(x, 64); err == nil {
			return &f
		}
	}
	return nil
}

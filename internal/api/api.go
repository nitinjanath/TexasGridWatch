// Package api serves Grid Watch forecasts and scores as JSON. It only reads: forecasts
// are written by models/R/07_forecast_tomorrow.R and scored by dbt.
package api

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const Disclaimer = "Grid Watch is an independent project, not affiliated with ERCOT. " +
	"Forecasts are estimates and must not be used for emergency or safety decisions."

// ErrNotFound is returned by a Store when nothing matches.
var ErrNotFound = errors.New("not found")

type Forecast struct {
	TargetDate    string          `json:"target_date"`
	IssuedAt      time.Time       `json:"issued_at"`
	ModelVersion  string          `json:"model_version"`
	PeakMW        float64         `json:"peak_mw"`
	RangeLowMW    float64         `json:"range_low_mw"`
	RangeHighMW   float64         `json:"range_high_mw"`
	RangeLevel    float64         `json:"range_level"`
	StressChance  float64         `json:"stress_chance"`
	RiskLevel     string          `json:"risk_level"`
	StressMeaning string          `json:"stress_definition"`
	Inputs        json.RawMessage `json:"inputs"`
}

type Score struct {
	Date             string   `json:"date"`
	GridWatchMW      float64  `json:"grid_watch_mw"`
	RangeLowMW       float64  `json:"range_low_mw"`
	RangeHighMW      float64  `json:"range_high_mw"`
	ActualMW         *float64 `json:"actual_mw"`
	ERCOTMW          *float64 `json:"ercot_mw"`
	GridWatchErrorMW *float64 `json:"grid_watch_error_mw"`
	ERCOTErrorMW     *float64 `json:"ercot_error_mw"`
	InRange          *bool    `json:"in_range"`
	StressChance     float64  `json:"stress_chance"`
	WasStress        *bool    `json:"was_stress"`
}

type Status struct {
	ScoredDays     int      `json:"scored_days"`
	From           *string  `json:"from"`
	To             *string  `json:"to"`
	GridWatchMAEMW *float64 `json:"grid_watch_mae_mw"`
	ERCOTMAEMW     *float64 `json:"ercot_mae_mw"`
	RangeCoverage  *float64 `json:"range_coverage"`
	Status         string   `json:"status"`
}

// Store is what the handlers need from the database.
type Store interface {
	LatestForecast(ctx context.Context) (Forecast, error)
	ForecastFor(ctx context.Context, date time.Time) (Forecast, error)
	Scores(ctx context.Context, from, to time.Time) ([]Score, error)
	Status(ctx context.Context) (Status, error)
}

type Server struct {
	Store        Store
	DownloadsDir string // CSVs served under /v1/downloads/
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok\n")) })
	mux.HandleFunc("GET /v1/forecast/latest", s.latest)
	mux.HandleFunc("GET /v1/forecast/{date}", s.forecastFor)
	mux.HandleFunc("GET /v1/scores", s.scores)
	mux.HandleFunc("GET /v1/status", s.status)
	mux.HandleFunc("GET /v1/downloads", s.listDownloads)
	mux.Handle("GET /v1/downloads/", http.StripPrefix("/v1/downloads/", http.FileServer(csvOnly{http.Dir(s.DownloadsDir)})))
	return logRequests(mux)
}

func (s *Server) latest(w http.ResponseWriter, r *http.Request) {
	f, err := s.Store.LatestForecast(r.Context())
	s.respondForecast(w, f, err)
}

func (s *Server) forecastFor(w http.ResponseWriter, r *http.Request) {
	d, err := time.Parse("2006-01-02", r.PathValue("date"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "date must be YYYY-MM-DD")
		return
	}
	f, err := s.Store.ForecastFor(r.Context(), d)
	s.respondForecast(w, f, err)
}

func (s *Server) respondForecast(w http.ResponseWriter, f Forecast, err error) {
	switch {
	case errors.Is(err, ErrNotFound):
		writeError(w, http.StatusNotFound, "no forecast for that date")
	case err != nil:
		log.Printf("forecast: %v", err)
		writeError(w, http.StatusInternalServerError, "internal error")
	default:
		f.RangeLevel = 0.8
		f.StressMeaning = "chance of at least one hour with real-time ERCOT hub-average price >= $500/MWh"
		writeJSON(w, http.StatusOK, map[string]any{"forecast": f, "disclaimer": Disclaimer})
	}
}

// scores: ?from=YYYY-MM-DD&to=YYYY-MM-DD, default the last 30 days, at most 366 days.
func (s *Server) scores(w http.ResponseWriter, r *http.Request) {
	to := time.Now().UTC().Truncate(24 * time.Hour)
	from := to.AddDate(0, 0, -30)
	var err error
	if v := r.URL.Query().Get("from"); v != "" {
		if from, err = time.Parse("2006-01-02", v); err != nil {
			writeError(w, http.StatusBadRequest, "from must be YYYY-MM-DD")
			return
		}
	}
	if v := r.URL.Query().Get("to"); v != "" {
		if to, err = time.Parse("2006-01-02", v); err != nil {
			writeError(w, http.StatusBadRequest, "to must be YYYY-MM-DD")
			return
		}
	}
	if to.Before(from) || to.Sub(from) > 366*24*time.Hour {
		writeError(w, http.StatusBadRequest, "need from <= to and at most 366 days")
		return
	}
	rows, err := s.Store.Scores(r.Context(), from, to)
	if err != nil {
		log.Printf("scores: %v", err)
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}
	if rows == nil {
		rows = []Score{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"from": from.Format("2006-01-02"), "to": to.Format("2006-01-02"),
		"scores": rows, "disclaimer": Disclaimer})
}

func (s *Server) status(w http.ResponseWriter, r *http.Request) {
	st, err := s.Store.Status(r.Context())
	if err != nil {
		log.Printf("status: %v", err)
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) listDownloads(w http.ResponseWriter, r *http.Request) {
	entries, err := os.ReadDir(s.DownloadsDir)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "downloads unavailable")
		return
	}
	files := []string{}
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".csv") {
			files = append(files, "/v1/downloads/"+e.Name())
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"files": files,
		"about":      "Out-of-sample history 2023-2025; see dashboard/README.md for column meanings.",
		"disclaimer": Disclaimer})
}

// csvOnly serves only top-level .csv files (no directory listings, no other files).
type csvOnly struct{ fs http.FileSystem }

func (c csvOnly) Open(name string) (http.File, error) {
	clean := strings.TrimPrefix(filepath.ToSlash(filepath.Clean("/"+name)), "/")
	if strings.Contains(clean, "/") || !strings.HasSuffix(clean, ".csv") {
		return nil, os.ErrNotExist
	}
	return c.fs.Open(clean)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	enc.SetEscapeHTML(false)
	enc.Encode(v)
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

func logRequests(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		h.ServeHTTP(w, r)
		log.Printf("%s %s %s", r.Method, r.URL.Path, time.Since(start).Round(time.Millisecond))
	})
}

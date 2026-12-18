package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeStore struct {
	forecasts map[string]Forecast
	gotFrom   time.Time
	gotTo     time.Time
}

func (f *fakeStore) LatestForecast(ctx context.Context) (Forecast, error) {
	var latest Forecast
	for d, fc := range f.forecasts {
		if d > latest.TargetDate {
			latest = fc
		}
	}
	if latest.TargetDate == "" {
		return latest, ErrNotFound
	}
	return latest, nil
}

func (f *fakeStore) ForecastFor(ctx context.Context, d time.Time) (Forecast, error) {
	fc, ok := f.forecasts[d.Format("2006-01-02")]
	if !ok {
		return fc, ErrNotFound
	}
	return fc, nil
}

func (f *fakeStore) Scores(ctx context.Context, from, to time.Time) ([]Score, error) {
	f.gotFrom, f.gotTo = from, to
	return nil, nil
}

func (f *fakeStore) Status(ctx context.Context) (Status, error) {
	return Status{Status: "ok"}, nil
}

func newServer(t *testing.T) (*Server, *fakeStore) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "daily_history.csv"), []byte("local_date,peak_mw\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "secret.txt"), []byte("no"), 0o644)
	st := &fakeStore{forecasts: map[string]Forecast{
		"2026-12-19": {TargetDate: "2026-12-19", PeakMW: 60625, RangeLowMW: 58143, RangeHighMW: 63659,
			StressChance: 0.009, RiskLevel: "Low", Inputs: json.RawMessage(`{}`)},
	}}
	return &Server{Store: st, DownloadsDir: dir}, st
}

func get(t *testing.T, s *Server, path string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	return rec
}

func TestLatestForecastIncludesDisclaimerAndRange(t *testing.T) {
	s, _ := newServer(t)
	rec := get(t, s, "/v1/forecast/latest")
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body)
	}
	var body struct {
		Forecast   Forecast `json:"forecast"`
		Disclaimer string   `json:"disclaimer"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body.Forecast.PeakMW != 60625 || body.Forecast.RangeLevel != 0.8 {
		t.Errorf("unexpected forecast %+v", body.Forecast)
	}
	if !strings.Contains(body.Disclaimer, "not affiliated with ERCOT") {
		t.Errorf("missing disclaimer: %q", body.Disclaimer)
	}
}

func TestForecastForDate(t *testing.T) {
	s, _ := newServer(t)
	cases := map[string]int{
		"/v1/forecast/2026-12-19": http.StatusOK,
		"/v1/forecast/2026-12-20": http.StatusNotFound,
		"/v1/forecast/tomorrow":   http.StatusBadRequest,
	}
	for path, want := range cases {
		if got := get(t, s, path).Code; got != want {
			t.Errorf("%s: got %d, want %d", path, got, want)
		}
	}
}

func TestScoresValidatesRange(t *testing.T) {
	s, st := newServer(t)
	if got := get(t, s, "/v1/scores?from=2026-12-01&to=2026-12-10").Code; got != http.StatusOK {
		t.Fatalf("valid range: got %d", got)
	}
	if st.gotFrom.Format("2006-01-02") != "2026-12-01" || st.gotTo.Format("2006-01-02") != "2026-12-10" {
		t.Errorf("store got %v..%v", st.gotFrom, st.gotTo)
	}
	for _, q := range []string{"from=2026-12-10&to=2026-12-01", "from=2020-01-01&to=2026-01-01", "from=bad"} {
		if got := get(t, s, "/v1/scores?"+q).Code; got != http.StatusBadRequest {
			t.Errorf("%s: got %d, want 400", q, got)
		}
	}
}

func TestDownloadsServeOnlyCSV(t *testing.T) {
	s, _ := newServer(t)
	if got := get(t, s, "/v1/downloads/daily_history.csv").Code; got != http.StatusOK {
		t.Errorf("csv: got %d", got)
	}
	for _, p := range []string{"/v1/downloads/secret.txt", "/v1/downloads/"} {
		if got := get(t, s, p).Code; got != http.StatusNotFound {
			t.Errorf("%s: got %d, want 404", p, got)
		}
	}
	// Traversal: the mux redirects to the cleaned path (/go.mod), which has no route.
	// What matters is that nothing outside the downloads folder is ever served.
	if rec := get(t, s, "/v1/downloads/../go.mod"); rec.Code == http.StatusOK || strings.Contains(rec.Body.String(), "module ") {
		t.Errorf("traversal served a file: %d %s", rec.Code, rec.Body)
	}
	if body := get(t, s, "/v1/downloads").Body.String(); !strings.Contains(body, "daily_history.csv") || strings.Contains(body, "secret") {
		t.Errorf("listing: %s", body)
	}
}

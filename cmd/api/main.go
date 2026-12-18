// Command api serves Grid Watch forecasts, live scores and downloadable data as JSON.
//
//	GET /v1/forecast/latest      newest official forecast
//	GET /v1/forecast/{date}      official forecast for YYYY-MM-DD
//	GET /v1/scores?from=&to=     live forecasts vs actuals and ERCOT (default last 30 days)
//	GET /v1/status               drift check over the last 28 scored days
//	GET /v1/downloads            list of CSV files; GET /v1/downloads/{file}.csv
//	GET /healthz
package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/nitinjanath/TexasGridWatch/internal/api"
	"github.com/nitinjanath/TexasGridWatch/internal/config"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
)

func main() {
	log.SetFlags(log.Ltime)
	cfg := config.Load()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	st, err := store.Open(ctx, cfg.DatabaseURL)
	if err != nil {
		log.Fatal(err)
	}
	defer st.Close()

	addr := ":" + getenv("PORT", "8080")
	srv := &http.Server{
		Addr: addr,
		Handler: (&api.Server{Store: api.PGStore{Pool: st.Pool},
			DownloadsDir: getenv("GRIDWATCH_DOWNLOADS_DIR", "dashboard/data")}).Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      30 * time.Second,
	}
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		srv.Shutdown(shutdown)
	}()
	log.Printf("listening on %s", addr)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}

func getenv(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

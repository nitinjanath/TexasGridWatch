// Command collector pulls ERCOT, EIA and weather data into PostgreSQL.
//
//	collector migrate
//	collector backfill -source eia-region -start 2022-01-01 -end 2024-12-31
//	collector daily
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"time"

	"github.com/nitinjanath/TexasGridWatch/internal/config"
	"github.com/nitinjanath/TexasGridWatch/internal/eia"
	"github.com/nitinjanath/TexasGridWatch/internal/ercot"
	"github.com/nitinjanath/TexasGridWatch/internal/fetch"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
	"github.com/nitinjanath/TexasGridWatch/internal/weather"
)

const usage = `usage:
  collector migrate
  collector backfill -source SOURCE -start YYYY-MM-DD -end YYYY-MM-DD
  collector daily [-lookback-days N]

sources: eia-region, eia-fuel, weather-forecast, weather-observed,
         ercot-price-archive (public yearly RT hub prices, no account),
         ercot-load, ercot-forecast, ercot-prices (need an ERCOT API account)`

func main() {
	log.SetFlags(log.Ltime)
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	if err := run(ctx, os.Args[1], os.Args[2:]); err != nil {
		log.Fatal(err)
	}
}

type app struct {
	cfg     config.Config
	store   *store.Store
	eia     *eia.Collector
	weather *weather.Collector
	ercot   *ercot.Collector
	archive *ercot.ArchiveCollector
}

func run(ctx context.Context, cmd string, args []string) error {
	cfg := config.Load()
	st, err := store.Open(ctx, cfg.DatabaseURL)
	if err != nil {
		return err
	}
	defer st.Close()
	fc := fetch.New(cfg.RawDir)
	a := &app{
		cfg:     cfg,
		store:   st,
		eia:     &eia.Collector{Store: st, Fetch: fc, APIKey: cfg.EIAKey},
		weather: &weather.Collector{Store: st, Fetch: fc},
		ercot: &ercot.Collector{Store: st, Fetch: fc, Username: cfg.ERCOTUsername,
			Password: cfg.ERCOTPassword, SubscriptionKey: cfg.ERCOTSubscriptionKey},
		archive: &ercot.ArchiveCollector{Store: st, Fetch: fc},
	}

	switch cmd {
	case "migrate":
		applied, err := st.Migrate(ctx)
		for _, n := range applied {
			log.Printf("applied %s", n)
		}
		if err == nil && len(applied) == 0 {
			log.Print("database is up to date")
		}
		return err
	case "backfill":
		fs := flag.NewFlagSet("backfill", flag.ExitOnError)
		source := fs.String("source", "", "data source")
		startS := fs.String("start", "", "first date, YYYY-MM-DD (UTC)")
		endS := fs.String("end", "", "last date, YYYY-MM-DD (UTC)")
		fs.Parse(args)
		start, err1 := time.Parse("2006-01-02", *startS)
		end, err2 := time.Parse("2006-01-02", *endS)
		if *source == "" || err1 != nil || err2 != nil || end.Before(start) {
			return errors.New(usage)
		}
		return a.collect(ctx, *source, start, end)
	case "daily":
		fs := flag.NewFlagSet("daily", flag.ExitOnError)
		lookback := fs.Int("lookback-days", 10, "re-pull this many past days so outages and revisions are caught")
		fs.Parse(args)
		return a.daily(ctx, *lookback)
	default:
		return errors.New(usage)
	}
}

// collect pulls one source for whole UTC dates [start, end].
func (a *app) collect(ctx context.Context, source string, start, end time.Time) error {
	lastHour := end.Add(23 * time.Hour)
	switch source {
	case "eia-region":
		return a.eia.Collect(ctx, eia.Region, start, lastHour, 50) // 4 series x 50 days < 5000 rows
	case "eia-fuel":
		return a.eia.Collect(ctx, eia.Fuel, start, lastHour, 20) // ~10 fuels x 20 days < 5000 rows
	case "weather-forecast":
		return a.weather.PreviousRuns(ctx, start, end, 92)
	case "weather-observed":
		return a.weather.Observed(ctx, start, end, 366)
	case "ercot-price-archive":
		return a.archive.RTHubPrices(ctx, start.Year(), end.Year())
	case "ercot-load", "ercot-forecast", "ercot-prices":
		if !a.cfg.HasERCOT() {
			return errors.New("ERCOT_USERNAME, ERCOT_PASSWORD and ERCOT_SUBSCRIPTION_KEY must be set (free account at apiexplorer.ercot.com)")
		}
		r := map[string]ercot.Report{"ercot-load": ercot.ActualLoad, "ercot-forecast": ercot.LoadForecast, "ercot-prices": ercot.HubPrices}[source]
		return a.ercot.Collect(ctx, r, start, end)
	}
	return fmt.Errorf("unknown source %q\n%s", source, usage)
}

// daily re-pulls a lookback window for every source plus today's live weather forecast.
// Change-only storage makes the overlap free, and a missed day is filled on the next run.
// It keeps going past a failing source and reports all failures at the end.
func (a *app) daily(ctx context.Context, lookback int) error {
	today := time.Now().UTC().Truncate(24 * time.Hour)
	start := today.AddDate(0, 0, -lookback)
	sources := []string{"eia-region", "eia-fuel", "weather-forecast", "ercot-price-archive"}
	if a.cfg.HasERCOT() {
		sources = append(sources, "ercot-load", "ercot-forecast", "ercot-prices")
	} else {
		log.Print("ERCOT credentials not set; skipping ERCOT sources")
	}
	var failed []string
	for _, s := range sources {
		end := today
		if s == "weather-forecast" {
			// Day-ahead (day1) values for tomorrow are what the live forecast uses.
			end = today.AddDate(0, 0, 2)
		}
		if err := a.collect(ctx, s, start, end); err != nil {
			log.Printf("FAILED %s: %v", s, err)
			failed = append(failed, s)
		}
	}
	if err := a.weather.Live(ctx); err != nil {
		log.Printf("FAILED weather-live: %v", err)
		failed = append(failed, "weather-live")
	}
	if len(failed) > 0 {
		return fmt.Errorf("daily run finished with failures: %s", strings.Join(failed, ", "))
	}
	log.Print("daily run OK")
	return nil
}

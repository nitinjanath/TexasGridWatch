// Package config reads settings from environment variables (and an optional .env file).
package config

import (
	"bufio"
	"os"
	"strings"
)

type Config struct {
	DatabaseURL          string
	RawDir               string
	EIAKey               string
	ERCOTUsername        string
	ERCOTPassword        string
	ERCOTSubscriptionKey string
}

// Load reads .env (if present) without overriding variables already set, then the environment.
func Load() Config {
	loadDotEnv(".env")
	return Config{
		DatabaseURL:          get("DATABASE_URL", "postgres:///gridwatch"),
		RawDir:               get("GRIDWATCH_RAW_DIR", "data/raw"),
		EIAKey:               get("EIA_API_KEY", "DEMO_KEY"),
		ERCOTUsername:        os.Getenv("ERCOT_USERNAME"),
		ERCOTPassword:        os.Getenv("ERCOT_PASSWORD"),
		ERCOTSubscriptionKey: os.Getenv("ERCOT_SUBSCRIPTION_KEY"),
	}
}

func (c Config) HasERCOT() bool {
	return c.ERCOTUsername != "" && c.ERCOTPassword != "" && c.ERCOTSubscriptionKey != ""
}

func get(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func loadDotEnv(path string) {
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	s := bufio.NewScanner(f)
	for s.Scan() {
		line := strings.TrimSpace(s.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.Trim(strings.TrimSpace(v), `"'`)
		if _, set := os.LookupEnv(k); !set {
			os.Setenv(k, v)
		}
	}
}

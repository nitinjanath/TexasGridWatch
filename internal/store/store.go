// Package store wraps PostgreSQL: migrations, the fetch log, and change-only inserts.
package store

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"sort"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/nitinjanath/TexasGridWatch/db"
)

type Store struct{ Pool *pgxpool.Pool }

func Open(ctx context.Context, url string) (*Store, error) {
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		return nil, fmt.Errorf("connect to %s: %w", url, err)
	}
	return &Store{Pool: pool}, nil
}

func (s *Store) Close() { s.Pool.Close() }

// Migrate applies embedded migrations that have not run yet, each in its own transaction.
func (s *Store) Migrate(ctx context.Context) ([]string, error) {
	if _, err := s.Pool.Exec(ctx, `create table if not exists public.schema_migrations (
		name text primary key, applied_at timestamptz not null default now())`); err != nil {
		return nil, err
	}
	names, err := fs.Glob(db.Migrations, "migrations/*.sql")
	if err != nil {
		return nil, err
	}
	sort.Strings(names)
	var applied []string
	for _, name := range names {
		var exists bool
		if err := s.Pool.QueryRow(ctx, `select exists(select 1 from schema_migrations where name=$1)`, name).Scan(&exists); err != nil {
			return applied, err
		}
		if exists {
			continue
		}
		sqlText, err := db.Migrations.ReadFile(name)
		if err != nil {
			return applied, err
		}
		err = pgx.BeginFunc(ctx, s.Pool, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, string(sqlText)); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `insert into schema_migrations(name) values ($1)`, name)
			return err
		})
		if err != nil {
			return applied, fmt.Errorf("%s: %w", name, err)
		}
		applied = append(applied, name)
	}
	return applied, nil
}

// Fetch is one row of raw.fetch_log.
type Fetch struct {
	ID        int64
	StartedAt time.Time
}

func (s *Store) StartFetch(ctx context.Context, source, endpoint string, params map[string]string) (Fetch, error) {
	p, _ := json.Marshal(params)
	var f Fetch
	err := s.Pool.QueryRow(ctx, `insert into raw.fetch_log(source, endpoint, params)
		values ($1,$2,$3) returning fetch_id, started_at`, source, endpoint, p).Scan(&f.ID, &f.StartedAt)
	return f, err
}

type FetchResult struct {
	HTTPStatus   int
	RawPath      string
	SHA256       string
	RowsReceived int
	RowsNew      int
	Err          error
}

func (s *Store) FinishFetch(ctx context.Context, f Fetch, r FetchResult) error {
	var errText *string
	if r.Err != nil {
		e := r.Err.Error()
		errText = &e
	}
	_, err := s.Pool.Exec(ctx, `update raw.fetch_log set finished_at=now(), http_status=$2, raw_path=$3,
		sha256=$4, rows_received=$5, rows_new=$6, error=$7 where fetch_id=$1`,
		f.ID, r.HTTPStatus, r.RawPath, r.SHA256, r.RowsReceived, r.RowsNew, errText)
	return err
}

// Table describes a raw table for InsertChanged.
type Table struct {
	Name      string   // e.g. raw.eia_region_hourly
	KeyCols   []string // natural key, excluding first_seen_at
	ValueCols []string
}

// InsertChanged stores rows (KeyCols then ValueCols, in order) that are new or whose
// values differ from the latest stored version of the same key. Duplicate keys within
// one batch keep the last occurrence. Returns the number of rows inserted.
func (s *Store) InsertChanged(ctx context.Context, t Table, f Fetch, rows [][]any) (int, error) {
	if len(rows) == 0 {
		return 0, nil
	}
	cols := append(append([]string{}, t.KeyCols...), t.ValueCols...)
	var inserted int64
	err := pgx.BeginFunc(ctx, s.Pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, fmt.Sprintf(
			`create temp table stage on commit drop as select %s from %s with no data`,
			strings.Join(cols, ","), t.Name)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `alter table stage add column seq bigserial`); err != nil {
			return err
		}
		if _, err := tx.CopyFrom(ctx, pgx.Identifier{"stage"}, cols, pgx.CopyFromRows(rows)); err != nil {
			return err
		}
		keyMatch := make([]string, len(t.KeyCols))
		for i, k := range t.KeyCols {
			keyMatch[i] = fmt.Sprintf("t.%s = s.%s", k, k)
		}
		sVals := prefixed("s.", t.ValueCols)
		lVals := prefixed("l.", t.ValueCols)
		q := fmt.Sprintf(`
			insert into %[1]s (%[2]s, fetch_id, first_seen_at)
			select %[3]s, $1, $2
			from (select distinct on (%[4]s) * from stage order by %[4]s, seq desc) s
			left join lateral (
				select true as found, %[5]s from %[1]s t
				where %[6]s order by t.first_seen_at desc limit 1
			) l on true
			where l.found is null or (%[7]s) is distinct from (%[8]s)`,
			t.Name, strings.Join(cols, ","), strings.Join(prefixed("s.", cols), ","),
			strings.Join(t.KeyCols, ","), strings.Join(t.ValueCols, ","),
			strings.Join(keyMatch, " and "), rowExpr(lVals), rowExpr(sVals))
		tag, err := tx.Exec(ctx, q, f.ID, f.StartedAt)
		inserted = tag.RowsAffected()
		return err
	})
	return int(inserted), err
}

func prefixed(p string, cols []string) []string {
	out := make([]string, len(cols))
	for i, c := range cols {
		out[i] = p + c
	}
	return out
}

// rowExpr builds a row constructor; ROW() is required for a single column.
func rowExpr(cols []string) string { return "row(" + strings.Join(cols, ",") + ")" }

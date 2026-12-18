// Package fetch does HTTP GETs with retries and saves every response body to disk
// before anything parses it, so a broken parser can be fixed and rerun.
package fetch

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

const maxWait = 60 * time.Second

type Client struct {
	HTTP   *http.Client
	RawDir string
	// MaxAttempts for retryable failures (network errors, 429, 5xx).
	MaxAttempts int
}

func New(rawDir string) *Client {
	return &Client{HTTP: &http.Client{Timeout: 90 * time.Second}, RawDir: rawDir, MaxAttempts: 5}
}

type Response struct {
	Status  int
	Body    []byte
	RawPath string
	SHA256  string
}

// Get fetches url with headers, retrying with backoff, then writes the body to
// RawDir/<source>/<YYYY-MM-DD>/<HHMMSS>_<sha8>.json.gz. A non-2xx final status is
// returned as an error along with the (saved) response.
func (c *Client) Get(ctx context.Context, source, url string, headers map[string]string) (*Response, error) {
	var lastErr error
	for attempt := 1; attempt <= c.MaxAttempts; attempt++ {
		if attempt > 1 {
			wait := time.Duration(1<<(attempt-2)) * 2 * time.Second
			if ra, ok := lastErr.(retryAfter); ok && ra.d > wait {
				wait = ra.d
			}
			// Cap waits so a scheduled run fails fast instead of hanging on a long Retry-After.
			wait = min(wait, maxWait)
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return nil, err
		}
		// Keep Go's default User-Agent: EIA's CDN returns 403 for unfamiliar ones.
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := c.HTTP.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			lastErr = err
			continue
		}
		if resp.StatusCode == 429 || resp.StatusCode >= 500 {
			lastErr = retryAfter{d: parseRetryAfter(resp.Header.Get("Retry-After")),
				err: fmt.Errorf("HTTP %d: %s", resp.StatusCode, snippet(body))}
			continue
		}
		out := &Response{Status: resp.StatusCode, Body: body}
		out.RawPath, out.SHA256, err = c.save(source, body)
		if err != nil {
			return out, fmt.Errorf("save raw: %w", err)
		}
		if resp.StatusCode/100 != 2 {
			return out, fmt.Errorf("HTTP %d: %s", resp.StatusCode, snippet(body))
		}
		return out, nil
	}
	return nil, fmt.Errorf("giving up after %d attempts: %w", c.MaxAttempts, lastErr)
}

func (c *Client) save(source string, body []byte) (string, string, error) {
	sum := sha256.Sum256(body)
	hexSum := hex.EncodeToString(sum[:])
	now := time.Now().UTC()
	dir := filepath.Join(c.RawDir, source, now.Format("2006-01-02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", hexSum, err
	}
	path := filepath.Join(dir, fmt.Sprintf("%s_%s.json.gz", now.Format("150405.000"), hexSum[:8]))
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	zw.Write(body)
	zw.Close()
	return path, hexSum, os.WriteFile(path, buf.Bytes(), 0o644)
}

type retryAfter struct {
	d   time.Duration
	err error
}

func (r retryAfter) Error() string { return r.err.Error() }
func (r retryAfter) Unwrap() error { return r.err }

func parseRetryAfter(v string) time.Duration {
	if n, err := strconv.Atoi(v); err == nil {
		return time.Duration(n) * time.Second
	}
	return 0
}

func snippet(b []byte) string {
	if len(b) > 300 {
		b = b[:300]
	}
	return string(b)
}

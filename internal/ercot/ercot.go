// Package ercot pulls reports from the ERCOT Public API (https://apiexplorer.ercot.com).
//
// Needs a free ERCOT API account: ERCOT_USERNAME, ERCOT_PASSWORD and
// ERCOT_SUBSCRIPTION_KEY. Not yet tested against the live API; field and
// parameter names below follow ERCOT's published API spec and should be
// checked against the API explorer on first run.
package ercot

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/nitinjanath/TexasGridWatch/internal/fetch"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
)

const (
	apiBase  = "https://api.ercot.com/api/public-reports/"
	tokenURL = "https://ercotb2c.b2clogin.com/ercotb2c.onmicrosoft.com/B2C_1_PUBAPI-ROPC-FLOW/oauth2/v2.0/token"
	// Public client ID that ERCOT documents for the ROPC token flow.
	clientID = "fec253ea-0d06-4272-a5e6-b478baeecd70"
	pageSize = 50000
)

// Report is one ERCOT public report endpoint.
type Report struct {
	ID        string   // e.g. np6-345-cd/act_sys_load_by_wzn
	FromParam string   // date-range filter, e.g. operDayFrom
	ToParam   string   // e.g. operDayTo
	KeyFields []string // natural key used for change-only storage
	Extra     map[string]string
}

var (
	// Actual hourly system load by weather zone.
	ActualLoad = Report{ID: "np6-345-cd/act_sys_load_by_wzn", FromParam: "operDayFrom", ToParam: "operDayTo",
		KeyFields: []string{"operDay", "hourEnding", "DSTFlag"}}
	// Seven-day load forecast by model and weather zone. Every posting is kept,
	// so the forecast that existed the day before can be recovered.
	LoadForecast = Report{ID: "np3-565-cd/lf_by_model_weather_zone", FromParam: "deliveryDateFrom", ToParam: "deliveryDateTo",
		KeyFields: []string{"postedDatetime", "deliveryDate", "hourEnding", "model", "DSTFlag"}}
	// Real-time settlement point prices at the hub average (15-minute intervals).
	HubPrices = Report{ID: "np6-905-cd/spp_node_zone_hub", FromParam: "deliveryDateFrom", ToParam: "deliveryDateTo",
		KeyFields: []string{"deliveryDate", "deliveryHour", "deliveryInterval", "settlementPoint", "DSTFlag"},
		Extra:     map[string]string{"settlementPoint": "HB_HUBAVG"}}
)

var table = store.Table{Name: "raw.ercot_report_rows",
	KeyCols: []string{"report_id", "row_key"}, ValueCols: []string{"payload"}}

type Collector struct {
	Store           *store.Store
	Fetch           *fetch.Client
	Username        string
	Password        string
	SubscriptionKey string

	mu       sync.Mutex
	token    string
	tokenExp time.Time
}

// Collect pulls report rows for dates [start, end], one day per request window.
func (c *Collector) Collect(ctx context.Context, r Report, start, end time.Time) error {
	for day := start; !day.After(end); day = day.AddDate(0, 0, 1) {
		for page := 1; ; page++ {
			totalPages, err := c.page(ctx, r, day, page)
			if err != nil {
				return fmt.Errorf("%s %s page %d: %w", r.ID, day.Format("2006-01-02"), page, err)
			}
			if page >= totalPages {
				break
			}
		}
	}
	return nil
}

type apiResponse struct {
	Meta struct {
		TotalPages int `json:"totalPages"`
	} `json:"_meta"`
	Fields []struct {
		Name string `json:"name"`
	} `json:"fields"`
	Data [][]any `json:"data"`
}

func (c *Collector) page(ctx context.Context, r Report, day time.Time, page int) (int, error) {
	d := day.Format("2006-01-02")
	q := url.Values{}
	q.Set(r.FromParam, d)
	q.Set(r.ToParam, d)
	q.Set("page", strconv.Itoa(page))
	q.Set("size", strconv.Itoa(pageSize))
	for k, v := range r.Extra {
		q.Set(k, v)
	}
	params := map[string]string{"date": d, "page": strconv.Itoa(page)}
	f, err := c.Store.StartFetch(ctx, "ercot", r.ID, params)
	if err != nil {
		return 0, err
	}
	res := store.FetchResult{}
	defer func() { c.Store.FinishFetch(ctx, f, res) }()

	tok, err := c.idToken(ctx)
	if err != nil {
		res.Err = err
		return 0, err
	}
	resp, err := c.Fetch.Get(ctx, "ercot", apiBase+r.ID+"?"+q.Encode(), map[string]string{
		"Authorization":             "Bearer " + tok,
		"Ocp-Apim-Subscription-Key": c.SubscriptionKey,
	})
	if resp != nil {
		res.HTTPStatus, res.RawPath, res.SHA256 = resp.Status, resp.RawPath, resp.SHA256
	}
	if err != nil {
		res.Err = err
		return 0, err
	}
	var body apiResponse
	if err := json.Unmarshal(resp.Body, &body); err != nil {
		res.Err = fmt.Errorf("decode: %w", err)
		return 0, res.Err
	}
	rows := make([][]any, 0, len(body.Data))
	for _, rec := range body.Data {
		obj := make(map[string]any, len(body.Fields))
		for i, fld := range body.Fields {
			if i < len(rec) {
				obj[fld.Name] = rec[i]
			}
		}
		keyParts := make([]string, len(r.KeyFields))
		for i, k := range r.KeyFields {
			v, ok := obj[k]
			if !ok {
				res.Err = fmt.Errorf("key field %q not in response fields; check the report spec", k)
				return 0, res.Err
			}
			keyParts[i] = fmt.Sprint(v)
		}
		payload, _ := json.Marshal(obj)
		rows = append(rows, []any{r.ID, strings.Join(keyParts, "|"), string(payload)})
	}
	res.RowsReceived = len(rows)
	res.RowsNew, res.Err = c.Store.InsertChanged(ctx, table, f, rows)
	log.Printf("ercot %s %s page %d: %d rows, %d new", r.ID, d, page, res.RowsReceived, res.RowsNew)
	return body.Meta.TotalPages, res.Err
}

// idToken gets (and caches for ~50 min) an ID token via ERCOT's ROPC flow.
func (c *Collector) idToken(ctx context.Context) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && time.Now().Before(c.tokenExp) {
		return c.token, nil
	}
	form := url.Values{}
	form.Set("username", c.Username)
	form.Set("password", c.Password)
	form.Set("grant_type", "password")
	form.Set("scope", "openid "+clientID+" offline_access")
	form.Set("client_id", clientID)
	form.Set("response_type", "id_token")
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := c.Fetch.HTTP.Do(req)
	if err != nil {
		return "", fmt.Errorf("ercot token: %w", err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	var t struct {
		IDToken string `json:"id_token"`
		Error   string `json:"error_description"`
	}
	json.Unmarshal(b, &t)
	if resp.StatusCode != 200 || t.IDToken == "" {
		return "", fmt.Errorf("ercot token: HTTP %d %s", resp.StatusCode, t.Error)
	}
	c.token, c.tokenExp = t.IDToken, time.Now().Add(50*time.Minute)
	return c.token, nil
}

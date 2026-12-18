package ercot

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"strconv"
	"strings"
	"time"

	"github.com/xuri/excelize/v2"

	"github.com/nitinjanath/TexasGridWatch/internal/fetch"
	"github.com/nitinjanath/TexasGridWatch/internal/store"
)

// Public ERCOT MIS document endpoints (no account needed).
const (
	docListURL  = "https://www.ercot.com/misapp/servlets/IceDocListJsonWS?reportTypeId="
	downloadURL = "https://www.ercot.com/misdownload/servlets/mirDownload?doclookupId="
	// Historical RTM Load Zone and Hub Prices: one zip per year, an .xlsx with a sheet per month.
	rtPriceArchiveReport = "13061"
)

var hubPriceTable = store.Table{Name: "raw.ercot_rt_hub_price",
	KeyCols:   []string{"settlement_point", "delivery_date", "delivery_hour", "delivery_interval", "repeated_hour"},
	ValueCols: []string{"price_usd_mwh"}}

// ArchiveCollector loads public yearly ERCOT archives.
type ArchiveCollector struct {
	Store *store.Store
	Fetch *fetch.Client
}

type docList struct {
	ListDocsByRptTypeRes struct {
		DocumentList []struct {
			Document struct {
				FriendlyName string `json:"FriendlyName"`
				DocID        string `json:"DocID"`
				PublishDate  string `json:"PublishDate"`
			} `json:"Document"`
		} `json:"DocumentList"`
	} `json:"ListDocsByRptTypeRes"`
}

// RTHubPrices loads the yearly real-time hub price archive for each year in [fromYear, toYear].
// The current year's file is republished during the year, so re-running picks up new months.
func (c *ArchiveCollector) RTHubPrices(ctx context.Context, fromYear, toYear int) error {
	resp, err := c.Fetch.Get(ctx, "ercot-archive-list", docListURL+rtPriceArchiveReport, nil)
	if err != nil {
		return fmt.Errorf("list archive documents: %w", err)
	}
	var list docList
	if err := json.Unmarshal(resp.Body, &list); err != nil {
		return fmt.Errorf("decode document list: %w", err)
	}
	docs := map[int]string{}
	for _, d := range list.ListDocsByRptTypeRes.DocumentList {
		name := d.Document.FriendlyName // e.g. RTMLZHBSPP_2025
		if y, err := strconv.Atoi(strings.TrimPrefix(name, "RTMLZHBSPP_")); err == nil {
			if _, seen := docs[y]; !seen { // list is newest first
				docs[y] = d.Document.DocID
			}
		}
	}
	for y := fromYear; y <= toYear; y++ {
		id, ok := docs[y]
		if !ok {
			return fmt.Errorf("no RT price archive listed for %d", y)
		}
		if err := c.loadYear(ctx, y, id); err != nil {
			return fmt.Errorf("RT price archive %d: %w", y, err)
		}
	}
	return nil
}

func (c *ArchiveCollector) loadYear(ctx context.Context, year int, docID string) error {
	f, err := c.Store.StartFetch(ctx, "ercot-rt-price-archive", downloadURL,
		map[string]string{"year": strconv.Itoa(year), "doc_id": docID})
	if err != nil {
		return err
	}
	res := store.FetchResult{}
	defer func() { c.Store.FinishFetch(ctx, f, res) }()

	resp, err := c.Fetch.Get(ctx, "ercot-rt-price-archive", downloadURL+docID, nil)
	if resp != nil {
		res.HTTPStatus, res.RawPath, res.SHA256 = resp.Status, resp.RawPath, resp.SHA256
	}
	if err != nil {
		res.Err = err
		return err
	}
	rows, err := parseRTPriceZip(resp.Body)
	if err != nil {
		res.Err = err
		return err
	}
	res.RowsReceived = len(rows)
	res.RowsNew, res.Err = c.Store.InsertChanged(ctx, hubPriceTable, f, rows)
	log.Printf("ercot RT hub prices %d: %d rows, %d new", year, res.RowsReceived, res.RowsNew)
	return res.Err
}

// parseRTPriceZip reads every monthly sheet and keeps trading-hub rows (HB_*).
func parseRTPriceZip(body []byte) ([][]any, error) {
	zr, err := zip.NewReader(bytes.NewReader(body), int64(len(body)))
	if err != nil {
		return nil, fmt.Errorf("open zip: %w", err)
	}
	var out [][]any
	for _, zf := range zr.File {
		if !strings.HasSuffix(strings.ToLower(zf.Name), ".xlsx") {
			continue
		}
		rc, err := zf.Open()
		if err != nil {
			return nil, err
		}
		data, err := io.ReadAll(rc)
		rc.Close()
		if err != nil {
			return nil, err
		}
		book, err := excelize.OpenReader(bytes.NewReader(data))
		if err != nil {
			return nil, fmt.Errorf("open %s: %w", zf.Name, err)
		}
		for _, sheet := range book.GetSheetList() {
			rows, err := parseSheet(book, sheet)
			if err != nil {
				book.Close()
				return nil, fmt.Errorf("%s/%s: %w", zf.Name, sheet, err)
			}
			out = append(out, rows...)
		}
		book.Close()
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no hub price rows found")
	}
	return out, nil
}

func parseSheet(book *excelize.File, sheet string) ([][]any, error) {
	it, err := book.Rows(sheet)
	if err != nil {
		return nil, err
	}
	defer it.Close()
	var col map[string]int
	var out [][]any
	for it.Next() {
		// Raw values: formatted text would turn 9000 into "9,000.00".
		cells, err := it.Columns(excelize.Options{RawCellValue: true})
		if err != nil {
			return nil, err
		}
		if col == nil { // header row
			col = map[string]int{}
			for i, h := range cells {
				col[strings.TrimSpace(h)] = i
			}
			for _, need := range []string{"Delivery Date", "Delivery Hour", "Delivery Interval",
				"Repeated Hour Flag", "Settlement Point Name", "Settlement Point Price"} {
				if _, ok := col[need]; !ok {
					return nil, fmt.Errorf("missing column %q (got %v)", need, cells)
				}
			}
			continue
		}
		get := func(name string) string {
			if i := col[name]; i < len(cells) {
				return strings.TrimSpace(cells[i])
			}
			return ""
		}
		point := get("Settlement Point Name")
		if !strings.HasPrefix(point, "HB_") {
			continue
		}
		date, err := time.Parse("01/02/2006", get("Delivery Date"))
		if err != nil {
			return nil, fmt.Errorf("bad date %q", get("Delivery Date"))
		}
		hour, err1 := strconv.Atoi(get("Delivery Hour"))
		interval, err2 := strconv.Atoi(get("Delivery Interval"))
		if err1 != nil || err2 != nil {
			return nil, fmt.Errorf("bad hour/interval %q/%q", get("Delivery Hour"), get("Delivery Interval"))
		}
		var price *float64
		if raw := strings.ReplaceAll(get("Settlement Point Price"), ",", ""); raw != "" {
			p, err := strconv.ParseFloat(raw, 64)
			if err != nil {
				return nil, fmt.Errorf("bad price %q on %s hour %d", raw, get("Delivery Date"), hour)
			}
			price = &p
		}
		out = append(out, []any{point, date, int16(hour), int16(interval), get("Repeated Hour Flag") == "Y", price})
	}
	return out, it.Error()
}

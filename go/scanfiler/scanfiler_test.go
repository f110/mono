package scanfiler

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"go.f110.dev/mono/go/dropbox"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/sakuraai"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestMain(m *testing.M) {
	_ = logger.Init()
	os.Exit(m.Run())
}

func TestParseExtraction(t *testing.T) {
	scanned := time.Date(2026, 3, 31, 16, 0, 0, 0, time.UTC)
	text := "納品請求書\n発行日 令和8年 3月 1日\n入庫日 2026年2月20日"
	cases := []struct {
		name    string
		content string
		date    string
		title   string
		invalid bool
	}{
		{name: "issued date", content: `{"issued_date":"2026-03-01","issued_date_text":"令和8年3月1日","title":"納品請求書"}`, date: "2026-03-01", title: "納品請求書"},
		{name: "no issued date", content: `{"issued_date":null,"issued_date_text":null,"title":"納品請求書"}`, date: "2026-04-01", title: "納品請求書"},
		{name: "same day as scanned in JST", content: `{"issued_date":"2026-04-01","issued_date_text":"令和8年 3月 1日","title":"a"}`, date: "2026-04-01", title: "a"},
		{name: "sanitized title", content: `{"issued_date":null,"issued_date_text":null,"title":" a/b "}`, date: "2026-04-01", title: "a_b"},
		{name: "not JSON", content: `納品請求書`, invalid: true},
		{name: "missing field", content: `{"issued_date":null,"title":"a"}`, invalid: true},
		{name: "wrong type", content: `{"issued_date":1,"issued_date_text":null,"title":"a"}`, invalid: true},
		{name: "empty title", content: `{"issued_date":null,"issued_date_text":null,"title":" "}`, invalid: true},
		{name: "invalid date", content: `{"issued_date":"2026-02-30","issued_date_text":"令和8年3月1日","title":"a"}`, invalid: true},
		{name: "after scanned", content: `{"issued_date":"2026-04-02","issued_date_text":"令和8年3月1日","title":"a"}`, invalid: true},
		{name: "text not found", content: `{"issued_date":"2026-03-01","issued_date_text":"2026年3月1日","title":"a"}`, invalid: true},
		{name: "no text", content: `{"issued_date":"2026-03-01","issued_date_text":null,"title":"a"}`, invalid: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			info, err := parseExtraction(tc.content, text, scanned)
			if tc.invalid {
				var invalidErr *InvalidResultError
				assertion.True(t, errors.As(err, &invalidErr))
				return
			}
			assertion.MustNoError(t, err)
			assertion.Equal(t, info.Date.Format(dateLayout), tc.date)
			assertion.Equal(t, info.Title, tc.title)
		})
	}
}

func TestScanDate(t *testing.T) {
	fallback := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	cases := []struct {
		pdf      string
		expected string
	}{
		{pdf: "<</CreationDate (D:20260331150000Z)>>", expected: "2026-04-01T00:00:00+09:00"},
		{pdf: "<</CreationDate (D:20260331150000)>>", expected: "2026-04-01T00:00:00+09:00"},
		{pdf: "<</CreationDate (D:20260331150000+09'00')>>", expected: "2026-03-31T15:00:00+09:00"},
		{pdf: "<</CreationDate (D:20260331150000-05'00)>>", expected: "2026-04-01T05:00:00+09:00"},
		{pdf: "<</CreationDate (D:20260331)>>", expected: "2026-03-31T09:00:00+09:00"},
		{pdf: "<</Producer (x)>>", expected: "2026-01-02T12:04:05+09:00"},
	}
	for _, tc := range cases {
		assertion.Equal(t, scanDate([]byte(tc.pdf), fallback).Format(time.RFC3339), tc.expected)
	}
}

func TestFileName(t *testing.T) {
	d := time.Date(2020, 1, 1, 0, 0, 0, 0, jst)
	assertion.Equal(t, fileName(d, "支払い明細書", 1), "20200101_支払い明細書.pdf")
	assertion.Equal(t, fileName(d, "支払い明細書", 2), "20200101_支払い明細書_2.pdf")
	assertion.Equal(t, fileName(d, "a:b*c\x01 ", 1), "20200101_a_b_c_.pdf")
	assertion.Equal(t, fileName(d, "パ", 1), "20200101_パ.pdf")

	long := fileName(d, strings.Repeat("あ", 100), 12)
	assertion.True(t, len(long) <= maxFileNameBytes)
	assertion.Equal(t, long, "20200101_"+strings.Repeat("あ", 79)+"_12.pdf")
}

func TestTitleFromFileName(t *testing.T) {
	assertion.Equal(t, titleFromFileName("20200101_支払い明細書.pdf"), "支払い明細書")
	assertion.Equal(t, titleFromFileName("20200101_支払い明細書_2.pdf"), "支払い明細書")
	assertion.Equal(t, titleFromFileName("支払い明細書.PDF"), "支払い明細書")
}

func TestLoadConfig(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	p := filepath.Join(t.TempDir(), "config.cue")
	assertion.MustNoError(t, os.WriteFile(p, []byte(`dropbox: app_key: "key"
sakura: api_key: "secret"
`), 0600))
	conf, err := LoadConfig(p)
	assertion.MustNoError(t, err)
	assertion.Equal(t, conf.Dropbox.AppKey, "key")
	assertion.Equal(t, conf.Dropbox.TokenFile, filepath.Join(home, ".config/scanfiler/token.json"))
	assertion.Equal(t, conf.Folders.Watch, "/ScanSnap")
	assertion.Equal(t, conf.Folders.Archive, "/書類")
	assertion.Equal(t, conf.Folders.Review, "/ScanSnap/要確認")
	assertion.Equal(t, conf.Sakura.Model, "gpt-oss-120b")
	assertion.Equal(t, conf.OCRmyPDF, "ocrmypdf")

	assertion.MustNoError(t, os.WriteFile(p, []byte(`dropbox: app_key: "key"`), 0600))
	_, err = LoadConfig(p)
	assertion.MustError(t, err)
}

func TestRun(t *testing.T) {
	dbx := newFakeDropbox(map[string]string{
		"/ScanSnap/a.pdf":             "<</CreationDate (D:20260331150000Z)>> a",
		"/ScanSnap/broken.pdf":        "broken",
		"/ScanSnap/unknown.pdf":       "<</CreationDate (D:20260331150000Z)>> unknown",
		"/ScanSnap/memo.txt":          "memo",
		"/書類/2026/20260301_納品請求書.pdf": "x",
	})
	t.Cleanup(dbx.server.Close)
	ai := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var body struct {
			Messages []sakuraai.Message `json:"messages"`
		}
		_ = json.NewDecoder(req.Body).Decode(&body)
		content := `{"issued_date":"2026-03-01","issued_date_text":"2026年3月1日","title":"納品請求書"}`
		if strings.Contains(body.Messages[1].Content, "unknown") {
			content = `{"issued_date":"2026-03-02","issued_date_text":"2026年3月2日","title":"納品請求書"}`
		}
		assertion.True(t, strings.Contains(body.Messages[1].Content, "既存の書類名の一覧:\n納品請求書\n"))
		_ = json.NewEncoder(w).Encode(map[string]any{"choices": []any{map[string]any{"message": map[string]any{"content": content}}}})
	}))
	t.Cleanup(ai.Close)

	ocrmypdf := filepath.Join(t.TempDir(), "ocrmypdf")
	assertion.MustNoError(t, os.WriteFile(ocrmypdf, []byte(`#!/bin/sh
while [ $# -gt 2 ]; do
  if [ "$1" = "--sidecar" ]; then sidecar=$2; fi
  shift
done
if grep -q broken "$1"; then exit 2; fi
{ echo "発行日 2026年 3月 1日"; cat "$1"; } > "$sidecar"
{ echo ocr; cat "$1"; } > "$2"
`), 0755))

	conf := &Config{OCRmyPDF: ocrmypdf}
	conf.Folders.Watch, conf.Folders.Archive, conf.Folders.Review = "/ScanSnap", "/書類", "/ScanSnap/要確認"
	f, err := NewFiler(dropbox.NewClientWithEndpoint(dbx.server.Client(), dbx.server.URL, dbx.server.URL), sakuraai.NewClientWithEndpoint(ai.Client(), ai.URL, "key"), conf)
	assertion.MustNoError(t, err)

	assertion.MustNoError(t, f.Run(t.Context(), true))
	assertion.Len(t, dbx.files, 5)

	assertion.MustNoError(t, f.Run(t.Context(), false))
	assertion.Equal(t, dbx.files, map[string]string{
		"/ScanSnap/memo.txt":            "memo",
		"/ScanSnap/要確認/broken.pdf":      "broken",
		"/ScanSnap/要確認/unknown.pdf":     "ocr\n<</CreationDate (D:20260331150000Z)>> unknown",
		"/書類/2026/20260301_納品請求書.pdf":   "x",
		"/書類/2026/20260301_納品請求書_2.pdf": "ocr\n<</CreationDate (D:20260331150000Z)>> a",
	})
}

type fakeDropbox struct {
	server *httptest.Server
	mu     sync.Mutex
	files  map[string]string
}

func newFakeDropbox(files map[string]string) *fakeDropbox {
	d := &fakeDropbox{files: files}
	mux := http.NewServeMux()
	mux.HandleFunc("/files/list_folder", func(w http.ResponseWriter, req *http.Request) {
		var arg struct {
			Path      string `json:"path"`
			Recursive bool   `json:"recursive"`
		}
		_ = json.NewDecoder(req.Body).Decode(&arg)
		d.mu.Lock()
		defer d.mu.Unlock()
		var entries []map[string]any
		for p := range d.files {
			rest, ok := strings.CutPrefix(p, arg.Path+"/")
			if !ok || (!arg.Recursive && strings.Contains(rest, "/")) {
				continue
			}
			entries = append(entries, map[string]any{".tag": "file", "name": filepath.Base(p), "path_display": p, "path_lower": strings.ToLower(p), "rev": "r"})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"entries": entries, "has_more": false})
	})
	mux.HandleFunc("/files/download", func(w http.ResponseWriter, req *http.Request) {
		var arg struct {
			Path string `json:"path"`
		}
		_ = json.Unmarshal([]byte(req.Header.Get("Dropbox-API-Arg")), &arg)
		d.mu.Lock()
		defer d.mu.Unlock()
		w.Header().Set("Dropbox-API-Result", `{"name":"x","rev":"r"}`)
		_, _ = io.WriteString(w, d.files[arg.Path])
	})
	mux.HandleFunc("/files/upload", func(w http.ResponseWriter, req *http.Request) {
		var arg struct {
			Path string `json:"path"`
		}
		_ = json.Unmarshal([]byte(req.Header.Get("Dropbox-API-Arg")), &arg)
		b, _ := io.ReadAll(req.Body)
		d.mu.Lock()
		defer d.mu.Unlock()
		if _, ok := d.files[arg.Path]; ok {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_, _ = io.WriteString(w, `{"error_summary":"path/conflict/file/.."}`)
			return
		}
		d.files[arg.Path] = string(b)
		_, _ = io.WriteString(w, `{}`)
	})
	mux.HandleFunc("/files/delete_v2", func(w http.ResponseWriter, req *http.Request) {
		var arg struct {
			Path      string `json:"path"`
			ParentRev string `json:"parent_rev"`
		}
		_ = json.NewDecoder(req.Body).Decode(&arg)
		d.mu.Lock()
		defer d.mu.Unlock()
		if arg.ParentRev != "r" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		delete(d.files, arg.Path)
		_, _ = io.WriteString(w, `{}`)
	})
	mux.HandleFunc("/files/move_v2", func(w http.ResponseWriter, req *http.Request) {
		var arg struct {
			FromPath string `json:"from_path"`
			ToPath   string `json:"to_path"`
		}
		_ = json.NewDecoder(req.Body).Decode(&arg)
		d.mu.Lock()
		defer d.mu.Unlock()
		d.files[arg.ToPath] = d.files[arg.FromPath]
		delete(d.files, arg.FromPath)
		_, _ = io.WriteString(w, `{}`)
	})
	d.server = httptest.NewServer(mux)
	return d
}

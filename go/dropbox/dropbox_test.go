package dropbox

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"go.f110.dev/mono/go/testing/assertion"
)

func TestClient(t *testing.T) {
	var gotArgs []map[string]any
	mux := http.NewServeMux()
	mux.HandleFunc("/files/list_folder", func(w http.ResponseWriter, req *http.Request) {
		var arg map[string]any
		_ = json.NewDecoder(req.Body).Decode(&arg)
		gotArgs = append(gotArgs, arg)
		_, _ = io.WriteString(w, `{"entries":[{".tag":"file","name":"a.pdf","path_display":"/ScanSnap/a.pdf","rev":"1"}],"cursor":"c1","has_more":true}`)
	})
	mux.HandleFunc("/files/list_folder/continue", func(w http.ResponseWriter, req *http.Request) {
		var arg map[string]any
		_ = json.NewDecoder(req.Body).Decode(&arg)
		gotArgs = append(gotArgs, arg)
		_, _ = io.WriteString(w, `{"entries":[{".tag":"folder","name":"要確認","path_display":"/ScanSnap/要確認"}],"cursor":"c2","has_more":false}`)
	})
	mux.HandleFunc("/files/download", func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Dropbox-API-Result", `{"name":"a.pdf","rev":"1","server_modified":"2026-01-02T03:04:05Z"}`)
		_, _ = io.WriteString(w, req.Header.Get("Dropbox-API-Arg"))
	})
	mux.HandleFunc("/files/upload", func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusConflict)
		_, _ = io.WriteString(w, `{"error_summary":"path/conflict/file/..","error":{".tag":"path"}}`)
	})
	s := httptest.NewServer(mux)
	t.Cleanup(s.Close)
	c := NewClientWithEndpoint(s.Client(), s.URL, s.URL)

	entries, err := c.ListFolder(t.Context(), "/ScanSnap", false)
	assertion.MustNoError(t, err)
	assertion.Len(t, entries, 2)
	assertion.True(t, entries[0].IsFile())
	assertion.False(t, entries[1].IsFile())
	assertion.Equal(t, entries[1].PathDisplay, "/ScanSnap/要確認")
	assertion.Equal(t, gotArgs, []map[string]any{{"path": "/ScanSnap", "recursive": false}, {"cursor": "c1"}})

	buf := new(bytes.Buffer)
	meta, err := c.Download(t.Context(), "/書類/a.pdf", buf)
	assertion.MustNoError(t, err)
	assertion.Equal(t, meta.Rev, "1")
	assertion.Equal(t, meta.ServerModified.Year(), 2026)
	assertion.Equal(t, buf.String(), `{"path":"/\u66f8\u985e/a.pdf"}`)

	_, err = c.Upload(t.Context(), "/書類/a.pdf", bytes.NewReader([]byte("pdf")))
	assertion.MustError(t, err)
	var apiErr *Error
	assertion.True(t, errors.As(err, &apiErr))
	assertion.True(t, apiErr.IsConflict())
	assertion.False(t, apiErr.IsNotFound())
}

func TestASCIIJSON(t *testing.T) {
	assertion.Equal(t, asciiJSON([]byte(`{"path":"/書類/𠮷.pdf"}`)), `{"path":"/\u66f8\u985e/\ud842\udfb7.pdf"}`)
}

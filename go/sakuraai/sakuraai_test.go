package sakuraai

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"go.f110.dev/mono/go/testing/assertion"
)

func TestChatCompletion(t *testing.T) {
	var gotAuth string
	var gotBody map[string]any
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		gotAuth = req.Header.Get("Authorization")
		gotBody = nil
		_ = json.NewDecoder(req.Body).Decode(&gotBody)
		if gotBody["model"] == "unknown" {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = io.WriteString(w, `{"error":"model not found"}`)
			return
		}
		_, _ = io.WriteString(w, `{"choices":[{"message":{"role":"assistant","content":"{\"title\":\"請求書\"}"}}]}`)
	}))
	t.Cleanup(s.Close)
	c := NewClientWithEndpoint(s.Client(), s.URL, "key")

	content, err := c.ChatCompletion(t.Context(), "gpt-oss-120b", []Message{{Role: "user", Content: "hi"}}, NewJSONSchemaFormat("doc", json.RawMessage(`{"type":"object"}`)))
	assertion.MustNoError(t, err)
	assertion.Equal(t, content, `{"title":"請求書"}`)
	assertion.Equal(t, gotAuth, "Bearer key")
	assertion.Equal(t, gotBody["response_format"], any(map[string]any{
		"type":        "json_schema",
		"json_schema": map[string]any{"name": "doc", "schema": map[string]any{"type": "object"}, "strict": true},
	}))

	_, err = c.ChatCompletion(t.Context(), "unknown", []Message{{Role: "user", Content: "hi"}}, nil)
	var apiErr *Error
	assertion.True(t, errors.As(err, &apiErr))
	assertion.Equal(t, apiErr.StatusCode, http.StatusBadRequest)
	_, ok := gotBody["response_format"]
	assertion.False(t, ok)
}

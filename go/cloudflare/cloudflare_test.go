package cloudflare

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/jarcoal/httpmock"

	"go.f110.dev/mono/go/testing/assertion"
)

func TestClient(t *testing.T) {
	tr := httpmock.NewMockTransport()
	var gotAuth string
	var gotRecord map[string]any
	tr.RegisterResponderWithQuery(http.MethodGet, Endpoint+"/zones", "name=login.f110.dev", httpmock.NewStringResponder(http.StatusOK, `{"success":true,"result":[]}`))
	tr.RegisterResponderWithQuery(http.MethodGet, Endpoint+"/zones", "name=f110.dev", func(req *http.Request) (*http.Response, error) {
		gotAuth = req.Header.Get("Authorization")
		return httpmock.NewStringResponse(http.StatusOK, `{"success":true,"result":[{"id":"zone1","name":"f110.dev","name_servers":["a.ns.cloudflare.com","b.ns.cloudflare.com"]}]}`), nil
	})
	tr.RegisterResponderWithQuery(http.MethodGet, Endpoint+"/zones", "name=example.com", httpmock.NewStringResponder(http.StatusOK, `{"success":true,"result":[]}`))
	tr.RegisterResponder(http.MethodPost, Endpoint+"/zones/zone1/dns_records", func(req *http.Request) (*http.Response, error) {
		_ = json.NewDecoder(req.Body).Decode(&gotRecord)
		return httpmock.NewStringResponse(http.StatusOK, `{"success":true,"result":{"id":"rec1","type":"TXT","name":"_acme-challenge.login.f110.dev","content":"\"value\"","ttl":60}}`), nil
	})
	tr.RegisterResponderWithQuery(http.MethodGet, Endpoint+"/zones/zone1/dns_records", "type=TXT&name=_acme-challenge.login.f110.dev",
		httpmock.NewStringResponder(http.StatusOK, `{"success":true,"result":[{"id":"rec1","type":"TXT","name":"_acme-challenge.login.f110.dev","content":"\"value\"","ttl":60}]}`))
	tr.RegisterResponder(http.MethodDelete, Endpoint+"/zones/zone1/dns_records/rec1", httpmock.NewStringResponder(http.StatusOK, `{"success":true,"result":{"id":"rec1"}}`))
	tr.RegisterNoResponder(httpmock.NewStringResponder(http.StatusForbidden, `{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}`))
	c := NewClientWithEndpoint(&http.Client{Transport: tr}, Endpoint, "token")

	zone, err := c.FindZone(t.Context(), "login.f110.dev")
	assertion.MustNoError(t, err)
	assertion.Equal(t, zone, &Zone{ID: "zone1", Name: "f110.dev", NameServers: []string{"a.ns.cloudflare.com", "b.ns.cloudflare.com"}})
	assertion.Equal(t, gotAuth, "Bearer token")

	_, err = c.FindZone(t.Context(), "example.com")
	assertion.MustError(t, err)

	record, err := c.CreateDNSRecord(t.Context(), "zone1", &DNSRecord{Type: "TXT", Name: "_acme-challenge.login.f110.dev", Content: `"value"`, TTL: 60})
	assertion.MustNoError(t, err)
	assertion.Equal(t, record.ID, "rec1")
	assertion.Equal(t, gotRecord, map[string]any{"type": "TXT", "name": "_acme-challenge.login.f110.dev", "content": `"value"`, "ttl": float64(60)})

	records, err := c.ListDNSRecords(t.Context(), "zone1", "TXT", "_acme-challenge.login.f110.dev")
	assertion.MustNoError(t, err)
	assertion.Equal(t, len(records), 1)
	assertion.Equal(t, records[0].ID, "rec1")

	assertion.MustNoError(t, c.DeleteDNSRecord(t.Context(), "zone1", "rec1"))

	err = c.DeleteDNSRecord(t.Context(), "zone1", "unknown")
	var apiErr *Error
	assertion.True(t, errors.As(err, &apiErr))
	assertion.Equal(t, apiErr.StatusCode, http.StatusForbidden)
}

func TestDNS01Solver(t *testing.T) {
	tr := httpmock.NewMockTransport()
	var records []*DNSRecord
	tr.RegisterResponder(http.MethodGet, Endpoint+"/zones",
		httpmock.NewStringResponder(http.StatusOK, `{"success":true,"result":[{"id":"zone1","name":"f110.dev","name_servers":["a.ns.cloudflare.com","b.ns.cloudflare.com"]}]}`))
	tr.RegisterResponder(http.MethodPost, Endpoint+"/zones/zone1/dns_records", func(req *http.Request) (*http.Response, error) {
		var r DNSRecord
		if err := json.NewDecoder(req.Body).Decode(&r); err != nil {
			return nil, err
		}
		r.ID = fmt.Sprintf("rec%d", len(records)+1)
		records = append(records, &r)
		return httpmock.NewJsonResponse(http.StatusOK, map[string]any{"success": true, "result": r})
	})
	tr.RegisterResponder(http.MethodGet, Endpoint+"/zones/zone1/dns_records", func(_ *http.Request) (*http.Response, error) {
		return httpmock.NewJsonResponse(http.StatusOK, map[string]any{"success": true, "result": records})
	})
	tr.RegisterResponder(http.MethodDelete, `=~^`+Endpoint+`/zones/zone1/dns_records/(\w+)\z`, func(req *http.Request) (*http.Response, error) {
		id := httpmock.MustGetSubmatch(req, 1)
		records = slices.DeleteFunc(records, func(r *DNSRecord) bool { return r.ID == id })
		return httpmock.NewStringResponse(http.StatusOK, `{"success":true,"result":{}}`), nil
	})
	solver := NewDNS01Solver(NewClientWithEndpoint(&http.Client{Transport: tr}, Endpoint, "token"))
	solver.pollInterval = time.Millisecond
	lookups := make(map[string]int)
	solver.lookupTXT = func(_ context.Context, nameServer, name string) ([]string, error) {
		lookups[nameServer]++
		if nameServer == "b.ns.cloudflare.com" && lookups[nameServer] < 3 {
			return nil, &net.DNSError{IsNotFound: true}
		}
		var txt []string
		for _, v := range records {
			if v.Name == name {
				txt = append(txt, strings.Trim(v.Content, `"`))
			}
		}
		return txt, nil
	}

	assertion.MustNoError(t, solver.Present(t.Context(), "_acme-challenge.login.f110.dev", "value"))
	assertion.Equal(t, len(records), 1)
	assertion.Equal(t, records[0].Content, `"value"`)
	assertion.Equal(t, lookups, map[string]int{"a.ns.cloudflare.com": 1, "b.ns.cloudflare.com": 3})

	records = append(records, &DNSRecord{ID: "other", Type: "TXT", Name: "_acme-challenge.login.f110.dev", Content: `"other"`})
	assertion.MustNoError(t, solver.CleanUp(t.Context(), "_acme-challenge.login.f110.dev", "value"))
	assertion.Equal(t, len(records), 1)
	assertion.Equal(t, records[0].ID, "other")

	solver.lookupTXT = func(_ context.Context, _, _ string) ([]string, error) { return nil, nil }
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Millisecond)
	defer cancel()
	assertion.MustError(t, solver.Present(ctx, "_acme-challenge.login.f110.dev", "value"))
}

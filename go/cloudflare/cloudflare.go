// Package cloudflare provides a client of the DNS API of Cloudflare and a solver of the ACME DNS-01 challenge.
package cloudflare

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"go.f110.dev/xerrors"
)

const (
	Endpoint = "https://api.cloudflare.com/client/v4"
)

type Client struct {
	httpClient *http.Client
	endpoint   string
	apiToken   string
}

func NewClient(apiToken string) *Client {
	return NewClientWithEndpoint(http.DefaultClient, Endpoint, apiToken)
}

func NewClientWithEndpoint(httpClient *http.Client, endpoint, apiToken string) *Client {
	return &Client{httpClient: httpClient, endpoint: endpoint, apiToken: apiToken}
}

// FindZone returns the zone which contains name. The parent domains of name are searched in order from the longest one.
func (c *Client) FindZone(ctx context.Context, name string) (*Zone, error) {
	labels := strings.Split(strings.TrimSuffix(name, "."), ".")
	for i := 0; i < len(labels)-1; i++ {
		var zones []*Zone
		if err := c.do(ctx, http.MethodGet, "/zones?"+url.Values{"name": {strings.Join(labels[i:], ".")}}.Encode(), nil, &zones); err != nil {
			return nil, err
		}
		if len(zones) > 0 {
			return zones[0], nil
		}
	}
	return nil, xerrors.NewfWithStack("cloudflare: zone of %s is not found", name)
}

func (c *Client) ListDNSRecords(ctx context.Context, zoneID, recordType, name string) ([]*DNSRecord, error) {
	var records []*DNSRecord
	q := url.Values{"type": {recordType}, "name": {name}}
	if err := c.do(ctx, http.MethodGet, "/zones/"+zoneID+"/dns_records?"+q.Encode(), nil, &records); err != nil {
		return nil, err
	}
	return records, nil
}

func (c *Client) CreateDNSRecord(ctx context.Context, zoneID string, record *DNSRecord) (*DNSRecord, error) {
	var created DNSRecord
	if err := c.do(ctx, http.MethodPost, "/zones/"+zoneID+"/dns_records", record, &created); err != nil {
		return nil, err
	}
	return &created, nil
}

func (c *Client) DeleteDNSRecord(ctx context.Context, zoneID, recordID string) error {
	return c.do(ctx, http.MethodDelete, "/zones/"+zoneID+"/dns_records/"+recordID, nil, nil)
}

func (c *Client) do(ctx context.Context, method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return xerrors.WithStack(err)
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.endpoint+path, body)
	if err != nil {
		return xerrors.WithStack(err)
	}
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Authorization", "Bearer "+c.apiToken)
	res, err := c.httpClient.Do(req)
	if err != nil {
		return xerrors.WithStack(err)
	}
	defer res.Body.Close()

	b, err := io.ReadAll(res.Body)
	if err != nil {
		return xerrors.WithStack(err)
	}
	if res.StatusCode != http.StatusOK {
		return xerrors.WithStack(&Error{StatusCode: res.StatusCode, Body: string(b)})
	}
	if out == nil {
		return nil
	}
	var r struct {
		Result json.RawMessage `json:"result"`
	}
	if err := json.Unmarshal(b, &r); err != nil {
		return xerrors.WithStack(err)
	}
	if err := json.Unmarshal(r.Result, out); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

type Zone struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	NameServers []string `json:"name_servers"`
}

type DNSRecord struct {
	ID      string `json:"id,omitempty"`
	Type    string `json:"type"`
	Name    string `json:"name"`
	Content string `json:"content"`
	TTL     int    `json:"ttl,omitempty"`
}

// Error is the error which is returned when the status code of the response is not 200.
type Error struct {
	StatusCode int
	Body       string
}

func (e *Error) Error() string {
	return fmt.Sprintf("cloudflare: status %d: %s", e.StatusCode, e.Body)
}

// DNS01Solver solves the ACME DNS-01 challenge by the TXT record on Cloudflare.
type DNS01Solver struct {
	client       *Client
	lookupTXT    func(ctx context.Context, nameServer, name string) ([]string, error)
	pollInterval time.Duration
}

func NewDNS01Solver(client *Client) *DNS01Solver {
	return &DNS01Solver{client: client, lookupTXT: lookupTXT, pollInterval: 5 * time.Second}
}

// Present creates the TXT record and waits until all authoritative name servers of the zone return the record.
func (s *DNS01Solver) Present(ctx context.Context, name, value string) error {
	zone, err := s.client.FindZone(ctx, name)
	if err != nil {
		return err
	}
	if _, err := s.client.CreateDNSRecord(ctx, zone.ID, &DNSRecord{Type: "TXT", Name: name, Content: strconv.Quote(value), TTL: 60}); err != nil {
		return err
	}

	// The name servers are polled one by one instead of concurrently. Present has to wait for the slowest name server anyway,
	// so the extra time is only the latency of the queries to the name servers which already have the record.
	// The resolver is created for each query and the queries are not cached so that the stale answer is never used.
	for _, ns := range zone.NameServers {
		for {
			txt, err := s.lookupTXT(ctx, ns, name)
			if err == nil && slices.Contains(txt, value) {
				break
			}
			select {
			case <-ctx.Done():
				return xerrors.WithMessagef(xerrors.WithStack(ctx.Err()), "TXT record %s is not propagated to %s", name, ns)
			case <-time.After(s.pollInterval):
			}
		}
	}
	return nil
}

// CleanUp deletes the TXT record which is created by Present.
func (s *DNS01Solver) CleanUp(ctx context.Context, name, value string) error {
	zone, err := s.client.FindZone(ctx, name)
	if err != nil {
		return err
	}
	records, err := s.client.ListDNSRecords(ctx, zone.ID, "TXT", name)
	if err != nil {
		return err
	}
	for _, v := range records {
		if strings.Trim(v.Content, `"`) != value {
			continue
		}
		if err := s.client.DeleteDNSRecord(ctx, zone.ID, v.ID); err != nil {
			return err
		}
	}
	return nil
}

func lookupTXT(ctx context.Context, nameServer, name string) ([]string, error) {
	r := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, net.JoinHostPort(nameServer, "53"))
		},
	}
	txt, err := r.LookupTXT(ctx, strings.TrimSuffix(name, ".")+".")
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return txt, nil
}

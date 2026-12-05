package grafana

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"

	"go.f110.dev/xerrors"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
)

const (
	userAgent = "mono-api-client"
)

type Client struct {
	host     string
	user     string
	password string

	client *http.Client
}

func NewClient(host, user, password string, transport http.RoundTripper) *Client {
	if transport == nil {
		transport = http.DefaultTransport
	}

	return &Client{host: host, user: user, password: password, client: &http.Client{Transport: otelhttp.NewTransport(transport)}}
}

func (c *Client) Users(ctx context.Context) ([]*User, error) {
	u, err := url.Parse(c.host)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	u.Path = "/api/users"

	req, err := c.newRequest(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	res, err := c.client.Do(req)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}

	users := make([]*User, 0)
	if err := json.NewDecoder(res.Body).Decode(&users); err != nil {
		return nil, xerrors.WithStack(err)
	}

	return users, nil
}

func (c *Client) AddUser(ctx context.Context, user *User) error {
	u, err := url.Parse(c.host)
	if err != nil {
		return err
	}
	u.Path = "/api/admin/users"

	buf := new(bytes.Buffer)
	if err := json.NewEncoder(buf).Encode(user); err != nil {
		return err
	}
	req, err := c.newRequest(ctx, http.MethodPost, u.String(), buf)
	if err != nil {
		return err
	}
	res, err := c.client.Do(req)
	if err != nil {
		return err
	}

	if res.StatusCode != http.StatusOK {
		return xerrors.Definef("failed create user: %s", res.Status).WithStack()
	}
	res.Body.Close()

	return nil
}

func (c *Client) DeleteUser(ctx context.Context, id int) error {
	u, err := url.Parse(c.host)
	if err != nil {
		return err
	}
	u.Path = fmt.Sprintf("/api/admin/users/%d", id)

	req, err := c.newRequest(ctx, http.MethodDelete, u.String(), nil)
	if err != nil {
		return err
	}
	res, err := c.client.Do(req)
	if err != nil {
		return err
	}

	if res.StatusCode != http.StatusOK {
		return xerrors.Definef("failed delete user: %s", res.Status).WithStack()
	}

	return nil
}

func (c *Client) ChangeUserPermission(ctx context.Context, id int, admin bool) error {
	u, err := url.Parse(c.host)
	if err != nil {
		return err
	}
	u.Path = fmt.Sprintf("/api/admin/users/%d/permissions", id)

	buf := new(bytes.Buffer)
	if err := json.NewEncoder(buf).Encode(UserPermission{admin}); err != nil {
		return err
	}
	req, err := c.newRequest(ctx, http.MethodPut, u.String(), buf)
	if err != nil {
		return err
	}
	res, err := c.client.Do(req)
	if err != nil {
		return err
	}

	if res.StatusCode != http.StatusOK {
		return xerrors.Definef("failed update user permission: %s", res.Status).WithStack()
	}

	return nil
}

func (c *Client) newRequest(ctx context.Context, method, url string, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, url, body)
	if err != nil {
		return nil, err
	}
	req.SetBasicAuth(c.user, c.password)
	req.Header.Set("User-Agent", userAgent)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/json")

	return req, nil
}

type User struct {
	Id            int
	Name          string
	Login         string
	Email         string
	Password      string
	IsAdmin       bool
	IsDisabled    bool
	LastSeenAt    time.Time
	LastSeenAtAge string
	AuthLabels    []string
}

type UserPermission struct {
	IsGrafanaAdmin bool
}

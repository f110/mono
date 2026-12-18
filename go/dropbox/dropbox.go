// Package dropbox provides a client of the Dropbox API v2.
// Only the endpoints which are required are implemented.
package dropbox

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode/utf16"

	"go.f110.dev/xerrors"
	"golang.org/x/oauth2"
)

const (
	APIEndpoint     = "https://api.dropboxapi.com/2"
	ContentEndpoint = "https://content.dropboxapi.com/2"
	AuthURL         = "https://www.dropbox.com/oauth2/authorize"
	TokenURL        = "https://api.dropboxapi.com/oauth2/token"
)

type Client struct {
	httpClient      *http.Client
	apiEndpoint     string
	contentEndpoint string
}

// NewClient returns the client. httpClient has to add the access token to the requests. e.g. the client which is made by oauth2.Config.Client.
func NewClient(httpClient *http.Client) *Client {
	return NewClientWithEndpoint(httpClient, APIEndpoint, ContentEndpoint)
}

func NewClientWithEndpoint(httpClient *http.Client, apiEndpoint, contentEndpoint string) *Client {
	return &Client{httpClient: httpClient, apiEndpoint: apiEndpoint, contentEndpoint: contentEndpoint}
}

// ListFolder returns all entries in path. It follows has_more until the end.
func (c *Client) ListFolder(ctx context.Context, path string, recursive bool) ([]*Metadata, error) {
	var res listFolderResult
	if err := c.rpc(ctx, "/files/list_folder", map[string]any{"path": path, "recursive": recursive}, &res); err != nil {
		return nil, err
	}
	entries := res.Entries
	for res.HasMore {
		cursor := res.Cursor
		res = listFolderResult{}
		if err := c.rpc(ctx, "/files/list_folder/continue", map[string]any{"cursor": cursor}, &res); err != nil {
			return nil, err
		}
		entries = append(entries, res.Entries...)
	}
	return entries, nil
}

// Download writes the content of path to w.
func (c *Client) Download(ctx context.Context, path string, w io.Writer) (*Metadata, error) {
	res, err := c.content(ctx, "/files/download", map[string]any{"path": path}, nil)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()

	var meta Metadata
	if err := json.Unmarshal([]byte(res.Header.Get("Dropbox-API-Result")), &meta); err != nil {
		return nil, xerrors.WithStack(err)
	}
	if _, err := io.Copy(w, res.Body); err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &meta, nil
}

// Upload creates the file at path. It doesn't overwrite nor rename the file. If the file already exists, it returns *Error which IsConflict returns true.
func (c *Client) Upload(ctx context.Context, path string, r io.Reader) (*Metadata, error) {
	res, err := c.content(ctx, "/files/upload", map[string]any{"path": path, "mode": "add", "autorename": false}, r)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()

	var meta Metadata
	if err := json.NewDecoder(res.Body).Decode(&meta); err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &meta, nil
}

// Delete deletes the file at path. If parentRev is not empty, the file is deleted only when the revision matches.
func (c *Client) Delete(ctx context.Context, path, parentRev string) error {
	arg := map[string]any{"path": path}
	if parentRev != "" {
		arg["parent_rev"] = parentRev
	}
	return c.rpc(ctx, "/files/delete_v2", arg, nil)
}

// Move moves the file from fromPath to toPath. It doesn't rename the file if toPath already exists.
func (c *Client) Move(ctx context.Context, fromPath, toPath string) error {
	return c.rpc(ctx, "/files/move_v2", map[string]any{"from_path": fromPath, "to_path": toPath, "autorename": false}, nil)
}

func (c *Client) rpc(ctx context.Context, endpoint string, arg any, out any) error {
	body, err := json.Marshal(arg)
	if err != nil {
		return xerrors.WithStack(err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.apiEndpoint+endpoint, bytes.NewReader(body))
	if err != nil {
		return xerrors.WithStack(err)
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := c.do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()

	if out == nil {
		return nil
	}
	if err := json.NewDecoder(res.Body).Decode(out); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func (c *Client) content(ctx context.Context, endpoint string, arg any, body io.Reader) (*http.Response, error) {
	a, err := json.Marshal(arg)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.contentEndpoint+endpoint, body)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	req.Header.Set("Dropbox-API-Arg", asciiJSON(a))
	if body != nil {
		req.Header.Set("Content-Type", "application/octet-stream")
	}
	return c.do(req)
}

func (c *Client) do(req *http.Request) (*http.Response, error) {
	res, err := c.httpClient.Do(req)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	if res.StatusCode == http.StatusOK {
		return res, nil
	}
	defer res.Body.Close()

	apiErr := &Error{StatusCode: res.StatusCode}
	b, err := io.ReadAll(res.Body)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	if strings.HasPrefix(res.Header.Get("Content-Type"), "application/json") {
		var e struct {
			ErrorSummary string `json:"error_summary"`
		}
		if err := json.Unmarshal(b, &e); err == nil {
			apiErr.Summary = e.ErrorSummary
		}
	}
	if apiErr.Summary == "" {
		apiErr.Summary = string(b)
	}
	return nil, xerrors.WithStack(apiErr)
}

// OAuth2Config returns the config for the app which uses PKCE. appKey is the client ID of the app.
func OAuth2Config(appKey string) *oauth2.Config {
	return &oauth2.Config{
		ClientID: appKey,
		Endpoint: oauth2.Endpoint{AuthURL: AuthURL, TokenURL: TokenURL, AuthStyle: oauth2.AuthStyleInParams},
	}
}

type Metadata struct {
	Tag            string    `json:".tag"`
	Name           string    `json:"name"`
	ID             string    `json:"id"`
	PathLower      string    `json:"path_lower"`
	PathDisplay    string    `json:"path_display"`
	Rev            string    `json:"rev"`
	Size           uint64    `json:"size"`
	ServerModified time.Time `json:"server_modified"`
}

// IsFile returns true if the entry is a file. The metadata of Download and Upload doesn't have the tag, but it is always a file.
func (m *Metadata) IsFile() bool {
	return m.Tag == "file" || m.Tag == ""
}

// Error is the error which is returned by the API.
type Error struct {
	StatusCode int
	// Summary is error_summary of the response. e.g. "path/conflict/file/.."
	Summary string
}

func (e *Error) Error() string {
	return fmt.Sprintf("dropbox: status %d: %s", e.StatusCode, e.Summary)
}

// IsConflict returns true if the error is caused by the file which already exists at the path.
func (e *Error) IsConflict() bool {
	return e.StatusCode == http.StatusConflict && (strings.HasPrefix(e.Summary, "path/conflict") || strings.HasPrefix(e.Summary, "to/conflict"))
}

// IsNotFound returns true if the error is caused by the path which doesn't exist.
func (e *Error) IsNotFound() bool {
	return e.StatusCode == http.StatusConflict && (strings.HasPrefix(e.Summary, "path/not_found") || strings.HasPrefix(e.Summary, "from_lookup/not_found"))
}

type listFolderResult struct {
	Entries []*Metadata `json:"entries"`
	Cursor  string      `json:"cursor"`
	HasMore bool        `json:"has_more"`
}

// asciiJSON escapes non-ASCII characters in b because the value of the HTTP header must be ASCII.
func asciiJSON(b []byte) string {
	var buf strings.Builder
	for _, r := range string(b) {
		if r < 0x80 {
			buf.WriteRune(r)
			continue
		}
		if r > 0xffff {
			r1, r2 := utf16.EncodeRune(r)
			fmt.Fprintf(&buf, `\u%04x\u%04x`, r1, r2)
			continue
		}
		fmt.Fprintf(&buf, `\u%04x`, r)
	}
	return buf.String()
}

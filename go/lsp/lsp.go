// Package lsp provides the client of the language servers which communicate by the Language Server Protocol over the
// standard input and output.
package lsp

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/textproto"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"go.f110.dev/xerrors"
)

const (
	FileCreated FileChangeType = 1
	FileChanged FileChangeType = 2
	FileDeleted FileChangeType = 3
)

// shutdownTimeout is the time to wait for the language server to exit after the shutdown request.
const shutdownTimeout = 5 * time.Second

// ErrExited is returned when the language server exits before it responds.
var ErrExited = errors.New("the language server exited")

// Client is the connection to the language server. The positions are the lines and the characters counted in UTF-16
// code units from 0, which is the default of the protocol.
type Client struct {
	cmd   *exec.Cmd
	stdin io.WriteCloser
	done  chan struct{}

	writeMu sync.Mutex

	mu      sync.Mutex
	nextID  int64
	pending map[int64]chan *message
	exited  bool
}

// Start starts the language server in dir and initializes it with dir as the root of the workspace. The language
// server keeps running after ctx is done, and exits when Close is called or the standard input is closed.
func Start(ctx context.Context, dir, name string, args ...string) (*Client, error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	if err := cmd.Start(); err != nil {
		return nil, xerrors.WithStack(err)
	}
	c := newClient(stdout, stdin, func() { _ = cmd.Wait() })
	c.cmd = cmd
	if err := c.initialize(ctx, dir); err != nil {
		_ = cmd.Process.Kill()
		<-c.done
		return nil, err
	}
	return c, nil
}

func newClient(r io.Reader, w io.WriteCloser, wait func()) *Client {
	c := &Client{stdin: w, done: make(chan struct{}), pending: make(map[int64]chan *message)}
	go func() {
		c.readLoop(r)
		wait()
		close(c.done)
	}()
	return c
}

// Done returns the channel which is closed when the language server exits.
func (c *Client) Done() <-chan struct{} {
	return c.done
}

// Definition returns the locations where the symbol at the position is defined.
func (c *Client) Definition(ctx context.Context, path string, line, character int) ([]Location, error) {
	return c.locations(ctx, "textDocument/definition", textDocumentPosition(path, line, character))
}

// References returns the locations where the symbol at the position is referenced. The declaration is not included.
func (c *Client) References(ctx context.Context, path string, line, character int) ([]Location, error) {
	return c.locations(ctx, "textDocument/references", referenceParams{
		textDocumentPositionParams: textDocumentPosition(path, line, character),
		Context:                    referenceContext{IncludeDeclaration: false},
	})
}

// Implementation returns the locations of the implementations of the symbol at the position.
func (c *Client) Implementation(ctx context.Context, path string, line, character int) ([]Location, error) {
	return c.locations(ctx, "textDocument/implementation", textDocumentPosition(path, line, character))
}

// DidChangeWatchedFiles notifies the language server of the changes of the files which are not opened.
func (c *Client) DidChangeWatchedFiles(events []FileEvent) error {
	type fileEvent struct {
		URI  string         `json:"uri"`
		Type FileChangeType `json:"type"`
	}
	changes := make([]fileEvent, 0, len(events))
	for _, v := range events {
		changes = append(changes, fileEvent{URI: fileURI(v.Path), Type: v.Type})
	}
	return c.notify("workspace/didChangeWatchedFiles", map[string]any{"changes": changes})
}

// Close shuts down the language server and waits for it to exit. The process is killed if it doesn't exit in time.
func (c *Client) Close() error {
	ctx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := c.call(ctx, "shutdown", nil, nil); err == nil {
		_ = c.notify("exit", nil)
	}
	_ = c.stdin.Close()
	select {
	case <-c.done:
	case <-ctx.Done():
		if c.cmd != nil {
			_ = c.cmd.Process.Kill()
		}
		<-c.done
	}
	return nil
}

func (c *Client) initialize(ctx context.Context, dir string) error {
	root := fileURI(dir)
	params := map[string]any{
		"processId":        os.Getpid(),
		"rootUri":          root,
		"workspaceFolders": []map[string]string{{"uri": root, "name": filepath.Base(dir)}},
		"capabilities": map[string]any{
			"workspace": map[string]any{
				"workspaceFolders":      true,
				"didChangeWatchedFiles": map[string]bool{"dynamicRegistration": true},
			},
		},
	}
	if err := c.call(ctx, "initialize", params, nil); err != nil {
		return err
	}
	return c.notify("initialized", struct{}{})
}

func (c *Client) locations(ctx context.Context, method string, params any) ([]Location, error) {
	var res json.RawMessage
	if err := c.call(ctx, method, params, &res); err != nil {
		return nil, err
	}
	return parseLocations(res)
}

// call sends the request and decodes the result into result if it is not nil.
func (c *Client) call(ctx context.Context, method string, params, result any) error {
	c.mu.Lock()
	if c.exited {
		c.mu.Unlock()
		return xerrors.WithStack(ErrExited)
	}
	c.nextID++
	id := c.nextID
	ch := make(chan *message, 1)
	c.pending[id] = ch
	c.mu.Unlock()

	rawID := json.RawMessage(strconv.FormatInt(id, 10))
	if err := c.write(&message{ID: rawID, Method: method, Params: params}); err != nil {
		c.forget(id)
		return err
	}
	select {
	case res, ok := <-ch:
		if !ok {
			return xerrors.WithStack(ErrExited)
		}
		if res.Error != nil {
			return xerrors.WithStack(res.Error)
		}
		if result == nil {
			return nil
		}
		if err := json.Unmarshal(res.Result, result); err != nil {
			return xerrors.WithMessagef(err, "failed to parse the result of %s", method)
		}
		return nil
	case <-ctx.Done():
		c.forget(id)
		_ = c.notify("$/cancelRequest", map[string]any{"id": id})
		return xerrors.WithStack(ctx.Err())
	}
}

func (c *Client) notify(method string, params any) error {
	return c.write(&message{Method: method, Params: params})
}

func (c *Client) forget(id int64) {
	c.mu.Lock()
	delete(c.pending, id)
	c.mu.Unlock()
}

func (c *Client) write(m *message) error {
	m.JSONRPC = "2.0"
	body, err := json.Marshal(m)
	if err != nil {
		return xerrors.WithStack(err)
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if _, err := io.WriteString(c.stdin, "Content-Length: "+strconv.Itoa(len(body))+"\r\n\r\n"); err != nil {
		return xerrors.WithStack(err)
	}
	if _, err := c.stdin.Write(body); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// readLoop dispatches the messages from the language server until the output is closed. The requests from the
// language server are answered with null because the client doesn't provide any feature for them.
func (c *Client) readLoop(r io.Reader) {
	defer func() {
		c.mu.Lock()
		c.exited = true
		for id, ch := range c.pending {
			close(ch)
			delete(c.pending, id)
		}
		c.mu.Unlock()
	}()

	br := bufio.NewReader(r)
	for {
		m, err := readMessage(br)
		if err != nil {
			return
		}
		switch {
		case m.Method != "" && m.ID != nil:
			_ = c.write(&message{ID: m.ID, Result: json.RawMessage("null")})
		case m.Method != "":
		default:
			id, err := strconv.ParseInt(string(m.ID), 10, 64)
			if err != nil {
				continue
			}
			c.mu.Lock()
			ch, ok := c.pending[id]
			delete(c.pending, id)
			c.mu.Unlock()
			if ok {
				ch <- m
			}
		}
	}
}

// Location is the range in the file. Path is the absolute path.
type Location struct {
	Path           string
	StartLine      int
	StartCharacter int
	EndLine        int
	EndCharacter   int
}

type FileChangeType int

// FileEvent is the change of the file. Path is the absolute path.
type FileEvent struct {
	Path string
	Type FileChangeType
}

// ResponseError is the error returned by the language server for the request.
type ResponseError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *ResponseError) Error() string {
	return e.Message
}

type message struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  any             `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *ResponseError  `json:"error,omitempty"`
}

type position struct {
	Line      int `json:"line"`
	Character int `json:"character"`
}

type lspRange struct {
	Start position `json:"start"`
	End   position `json:"end"`
}

type textDocumentPositionParams struct {
	TextDocument struct {
		URI string `json:"uri"`
	} `json:"textDocument"`
	Position position `json:"position"`
}

type referenceContext struct {
	IncludeDeclaration bool `json:"includeDeclaration"`
}

type referenceParams struct {
	textDocumentPositionParams
	Context referenceContext `json:"context"`
}

// locationOrLink is Location or LocationLink of the protocol.
type locationOrLink struct {
	URI                  string    `json:"uri"`
	Range                lspRange  `json:"range"`
	TargetURI            string    `json:"targetUri"`
	TargetSelectionRange *lspRange `json:"targetSelectionRange"`
}

func readMessage(r *bufio.Reader) (*message, error) {
	header, err := textproto.NewReader(r).ReadMIMEHeader()
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	length, err := strconv.Atoi(header.Get("Content-Length"))
	if err != nil {
		return nil, xerrors.WithMessagef(err, "invalid Content-Length: %q", header.Get("Content-Length"))
	}
	body := make([]byte, length)
	if _, err := io.ReadFull(r, body); err != nil {
		return nil, xerrors.WithStack(err)
	}
	var m struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Result json.RawMessage `json:"result"`
		Error  *ResponseError  `json:"error"`
	}
	if err := json.Unmarshal(body, &m); err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &message{ID: m.ID, Method: m.Method, Result: m.Result, Error: m.Error}, nil
}

// parseLocations parses the result which is Location, []Location, []LocationLink or null.
func parseLocations(raw json.RawMessage) ([]Location, error) {
	var links []locationOrLink
	switch {
	case len(raw) == 0 || string(raw) == "null":
		return nil, nil
	case raw[0] == '[':
		if err := json.Unmarshal(raw, &links); err != nil {
			return nil, xerrors.WithStack(err)
		}
	default:
		var l locationOrLink
		if err := json.Unmarshal(raw, &l); err != nil {
			return nil, xerrors.WithStack(err)
		}
		links = append(links, l)
	}

	locations := make([]Location, 0, len(links))
	for _, v := range links {
		uri, r := v.URI, v.Range
		if v.TargetURI != "" {
			uri = v.TargetURI
			if v.TargetSelectionRange != nil {
				r = *v.TargetSelectionRange
			}
		}
		u, err := url.Parse(uri)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		if u.Scheme != "file" {
			continue
		}
		locations = append(locations, Location{
			Path:           filepath.FromSlash(u.Path),
			StartLine:      r.Start.Line,
			StartCharacter: r.Start.Character,
			EndLine:        r.End.Line,
			EndCharacter:   r.End.Character,
		})
	}
	return locations, nil
}

func textDocumentPosition(path string, line, character int) textDocumentPositionParams {
	var p textDocumentPositionParams
	p.TextDocument.URI = fileURI(path)
	p.Position = position{Line: line, Character: character}
	return p
}

func fileURI(path string) string {
	return (&url.URL{Scheme: "file", Path: filepath.ToSlash(path)}).String()
}

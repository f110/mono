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

// semanticTokenTypes and semanticTokenModifiers are the names of the semantic tokens which the client understands. They
// are the ones predefined by the protocol.
var (
	semanticTokenTypes = []string{
		"namespace", "type", "class", "enum", "interface", "struct", "typeParameter", "parameter", "variable", "property", "enumMember",
		"event", "function", "method", "macro", "keyword", "modifier", "comment", "string", "number", "regexp", "operator", "decorator", "label",
	}
	semanticTokenModifiers = []string{
		"declaration", "definition", "readonly", "static", "deprecated", "abstract", "async", "modification", "documentation", "defaultLibrary",
	}
	// symbolKinds is the names of SymbolKind of the protocol. SymbolKind is the index from 1.
	symbolKinds = []string{
		"file", "module", "namespace", "package", "class", "method", "property", "field", "constructor", "enum", "interface", "function", "variable",
		"constant", "string", "number", "boolean", "array", "object", "key", "null", "enumMember", "struct", "event", "operator", "typeParameter",
	}
)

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

	// legend is the names of the types and the modifiers of the semantic tokens. It is set by initialize.
	legend semanticTokensLegend
}

// Start starts the language server in dir and initializes it with dir as the root of the workspace. options are the
// initialization options which are specific to the language server. The language server keeps running after ctx is
// done, and exits when Close is called or the standard input is closed.
func Start(ctx context.Context, dir string, options map[string]any, name string, args ...string) (*Client, error) {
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
	if err := c.initialize(ctx, dir, options); err != nil {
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

// SemanticTokens returns the tokens of the whole file classified by the language server. The tokens are sorted by the
// position.
func (c *Client) SemanticTokens(ctx context.Context, path string) ([]SemanticToken, error) {
	var res *struct {
		Data []int `json:"data"`
	}
	if err := c.call(ctx, "textDocument/semanticTokens/full", map[string]any{"textDocument": textDocumentIdentifier{URI: fileURI(path)}}, &res); err != nil {
		return nil, err
	}
	if res == nil {
		return nil, nil
	}
	return decodeSemanticTokens(res.Data, c.legend), nil
}

// DocumentSymbols returns the symbols declared in the file. The symbols declared in the symbol are its children.
func (c *Client) DocumentSymbols(ctx context.Context, path string) ([]DocumentSymbol, error) {
	var res []documentSymbol
	if err := c.call(ctx, "textDocument/documentSymbol", map[string]any{"textDocument": textDocumentIdentifier{URI: fileURI(path)}}, &res); err != nil {
		return nil, err
	}
	return toDocumentSymbols(res), nil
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

func (c *Client) initialize(ctx context.Context, dir string, options map[string]any) error {
	root := fileURI(dir)
	params := map[string]any{
		"processId":             os.Getpid(),
		"rootUri":               root,
		"workspaceFolders":      []map[string]string{{"uri": root, "name": filepath.Base(dir)}},
		"initializationOptions": options,
		"capabilities": map[string]any{
			"workspace": map[string]any{
				"workspaceFolders":      true,
				"didChangeWatchedFiles": map[string]bool{"dynamicRegistration": true},
			},
			"textDocument": map[string]any{
				"semanticTokens": map[string]any{
					"requests":       map[string]bool{"full": true},
					"tokenTypes":     semanticTokenTypes,
					"tokenModifiers": semanticTokenModifiers,
					"formats":        []string{"relative"},
				},
				"documentSymbol": map[string]bool{"hierarchicalDocumentSymbolSupport": true},
			},
		},
	}
	var res struct {
		Capabilities struct {
			SemanticTokensProvider *struct {
				Legend semanticTokensLegend `json:"legend"`
			} `json:"semanticTokensProvider"`
		} `json:"capabilities"`
	}
	if err := c.call(ctx, "initialize", params, &res); err != nil {
		return err
	}
	if p := res.Capabilities.SemanticTokensProvider; p != nil {
		c.legend = p.Legend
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

// SemanticToken is the token in the file. Line and Character are counted from 0, and Character and Length are counted in
// UTF-16 code units. Type and Modifiers are the names defined by the protocol (e.g. namespace, variable and readonly).
type SemanticToken struct {
	Line      int
	Character int
	Length    int
	Type      string
	Modifiers []string
}

// DocumentSymbol is the symbol declared in the file. Line, StartCharacter and EndCharacter are the range of the name.
// Line is counted from 0, and the characters are counted in UTF-16 code units. Kind is the name of SymbolKind defined
// by the protocol (e.g. struct, method and field), and is empty if it is unknown.
type DocumentSymbol struct {
	Name           string
	Kind           string
	Line           int
	StartCharacter int
	EndCharacter   int
	Children       []DocumentSymbol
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

type textDocumentIdentifier struct {
	URI string `json:"uri"`
}

type textDocumentPositionParams struct {
	TextDocument textDocumentIdentifier `json:"textDocument"`
	Position     position               `json:"position"`
}

type semanticTokensLegend struct {
	TokenTypes     []string `json:"tokenTypes"`
	TokenModifiers []string `json:"tokenModifiers"`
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

type documentSymbol struct {
	Name           string           `json:"name"`
	Kind           int              `json:"kind"`
	SelectionRange lspRange         `json:"selectionRange"`
	Children       []documentSymbol `json:"children"`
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
	return textDocumentPositionParams{TextDocument: textDocumentIdentifier{URI: fileURI(path)}, Position: position{Line: line, Character: character}}
}

func fileURI(path string) string {
	return (&url.URL{Scheme: "file", Path: filepath.ToSlash(path)}).String()
}

// decodeSemanticTokens decodes data whose tokens are the 5 integers relative to the previous token.
func decodeSemanticTokens(data []int, legend semanticTokensLegend) []SemanticToken {
	tokens := make([]SemanticToken, 0, len(data)/5)
	var line, character int
	for i := 0; i+5 <= len(data); i += 5 {
		if data[i] > 0 {
			line += data[i]
			character = 0
		}
		character += data[i+1]
		t := SemanticToken{Line: line, Character: character, Length: data[i+2]}
		if data[i+3] < len(legend.TokenTypes) {
			t.Type = legend.TokenTypes[data[i+3]]
		}
		for j, m := range legend.TokenModifiers {
			if data[i+4]&(1<<j) != 0 {
				t.Modifiers = append(t.Modifiers, m)
			}
		}
		tokens = append(tokens, t)
	}
	return tokens
}

func toDocumentSymbols(symbols []documentSymbol) []DocumentSymbol {
	if len(symbols) == 0 {
		return nil
	}
	res := make([]DocumentSymbol, 0, len(symbols))
	for _, v := range symbols {
		var kind string
		if v.Kind >= 1 && v.Kind <= len(symbolKinds) {
			kind = symbolKinds[v.Kind-1]
		}
		res = append(res, DocumentSymbol{
			Name:           v.Name,
			Kind:           kind,
			Line:           v.SelectionRange.Start.Line,
			StartCharacter: v.SelectionRange.Start.Character,
			EndCharacter:   v.SelectionRange.End.Character,
			Children:       toDocumentSymbols(v.Children),
		})
	}
	return res
}

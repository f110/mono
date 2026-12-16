package lsp

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"testing"

	"go.f110.dev/mono/go/testing/assertion"
)

// fakeServer is the language server which responds to the requests by respond. The requests from the client are sent
// to requests.
type fakeServer struct {
	r        *bufio.Reader
	w        io.WriteCloser
	requests chan map[string]any
}

func newFakeClient(t *testing.T) (*Client, *fakeServer) {
	t.Helper()

	clientR, serverW := io.Pipe()
	serverR, clientW := io.Pipe()
	c := newClient(clientR, clientW, func() {})
	s := &fakeServer{r: bufio.NewReader(serverR), w: serverW, requests: make(chan map[string]any, 10)}
	t.Cleanup(func() {
		_ = serverW.Close()
		_ = serverR.Close()
		<-c.Done()
	})
	return c, s
}

func (s *fakeServer) read(t *testing.T) map[string]any {
	t.Helper()

	header, err := s.r.ReadString('\n')
	assertion.MustNoError(t, err)
	length, err := strconv.Atoi(header[len("Content-Length: ") : len(header)-2])
	assertion.MustNoError(t, err)
	_, err = s.r.ReadString('\n')
	assertion.MustNoError(t, err)
	body := make([]byte, length)
	_, err = io.ReadFull(s.r, body)
	assertion.MustNoError(t, err)
	var m map[string]any
	assertion.MustNoError(t, json.Unmarshal(body, &m))
	return m
}

func (s *fakeServer) write(t *testing.T, m any) {
	t.Helper()

	body, err := json.Marshal(m)
	assertion.MustNoError(t, err)
	_, err = io.WriteString(s.w, "Content-Length: "+strconv.Itoa(len(body))+"\r\n\r\n"+string(body))
	assertion.MustNoError(t, err)
}

func TestDefinition(t *testing.T) {
	c, s := newFakeClient(t)

	type result struct {
		locations []Location
		err       error
	}
	done := make(chan result)
	go func() {
		l, err := c.Definition(t.Context(), "/src/mono/main.go", 3, 5)
		done <- result{l, err}
	}()

	req := s.read(t)
	assertion.Equal[any](t, req["method"], "textDocument/definition")
	assertion.Equal[any](t, req["params"], map[string]any{
		"textDocument": map[string]any{"uri": "file:///src/mono/main.go"},
		"position":     map[string]any{"line": float64(3), "character": float64(5)},
	})
	s.write(t, map[string]any{"jsonrpc": "2.0", "id": 100, "method": "workspace/configuration", "params": map[string]any{}})
	reply := s.read(t)
	assertion.Equal[any](t, reply["id"], float64(100))
	_, ok := reply["result"]
	assertion.True(t, ok)
	s.write(t, map[string]any{"jsonrpc": "2.0", "method": "window/logMessage", "params": map[string]any{"message": "loading"}})
	s.write(t, map[string]any{
		"jsonrpc": "2.0",
		"id":      req["id"],
		"result": []map[string]any{{
			"uri":   "file:///src/mono/lib%20x/lib.go",
			"range": map[string]any{"start": map[string]any{"line": 10, "character": 5}, "end": map[string]any{"line": 10, "character": 9}},
		}},
	})

	res := <-done
	assertion.MustNoError(t, res.err)
	assertion.Equal(t, res.locations, []Location{{Path: "/src/mono/lib x/lib.go", StartLine: 10, StartCharacter: 5, EndLine: 10, EndCharacter: 9}})
}

func TestReferencesExcludesDeclaration(t *testing.T) {
	c, s := newFakeClient(t)

	done := make(chan error)
	go func() {
		_, err := c.References(t.Context(), "/src/mono/main.go", 0, 0)
		done <- err
	}()

	req := s.read(t)
	assertion.Equal[any](t, req["method"], "textDocument/references")
	params := req["params"].(map[string]any)
	assertion.Equal[any](t, params["context"], map[string]any{"includeDeclaration": false})
	s.write(t, map[string]any{"jsonrpc": "2.0", "id": req["id"], "result": nil})
	assertion.MustNoError(t, <-done)
}

func TestResponseError(t *testing.T) {
	c, s := newFakeClient(t)

	done := make(chan error)
	go func() {
		_, err := c.Implementation(t.Context(), "/src/mono/main.go", 0, 0)
		done <- err
	}()

	req := s.read(t)
	s.write(t, map[string]any{"jsonrpc": "2.0", "id": req["id"], "error": map[string]any{"code": 0, "message": "x is a var, not a type"}})
	err := <-done
	resErr, ok := errors.AsType[*ResponseError](err)
	if !ok {
		t.Fatalf("the error is not ResponseError: %v", err)
	}
	assertion.Equal(t, resErr.Message, "x is a var, not a type")
}

func TestCallFailsAfterServerExits(t *testing.T) {
	c, s := newFakeClient(t)

	done := make(chan error)
	go func() {
		_, err := c.Definition(t.Context(), "/src/mono/main.go", 0, 0)
		done <- err
	}()
	s.read(t)
	assertion.MustNoError(t, s.w.Close())

	assertion.True(t, errors.Is(<-done, ErrExited))
	_, err := c.Definition(t.Context(), "/src/mono/main.go", 0, 0)
	assertion.True(t, errors.Is(err, ErrExited))
}

func TestDidChangeWatchedFiles(t *testing.T) {
	c, s := newFakeClient(t)

	go func() {
		_ = c.DidChangeWatchedFiles([]FileEvent{{Path: "/src/mono/a.go", Type: FileChanged}, {Path: "/src/mono/b.go", Type: FileDeleted}})
	}()

	req := s.read(t)
	assertion.Equal[any](t, req["method"], "workspace/didChangeWatchedFiles")
	_, hasID := req["id"]
	assertion.False(t, hasID)
	assertion.Equal[any](t, req["params"], map[string]any{"changes": []any{
		map[string]any{"uri": "file:///src/mono/a.go", "type": float64(2)},
		map[string]any{"uri": "file:///src/mono/b.go", "type": float64(3)},
	}})
}

func TestSemanticTokens(t *testing.T) {
	c, s := newFakeClient(t)
	c.legend = semanticTokensLegend{TokenTypes: []string{"namespace", "variable"}, TokenModifiers: []string{"definition", "readonly"}}

	type result struct {
		tokens []SemanticToken
		err    error
	}
	done := make(chan result)
	go func() {
		tokens, err := c.SemanticTokens(t.Context(), "/src/mono/main.go")
		done <- result{tokens, err}
	}()

	req := s.read(t)
	assertion.Equal[any](t, req["method"], "textDocument/semanticTokens/full")
	assertion.Equal[any](t, req["params"], map[string]any{"textDocument": map[string]any{"uri": "file:///src/mono/main.go"}})
	s.write(t, map[string]any{"jsonrpc": "2.0", "id": req["id"], "result": map[string]any{"data": []int{1, 2, 3, 0, 0, 0, 5, 4, 1, 3, 2, 0, 1, 0, 0}}})

	res := <-done
	assertion.MustNoError(t, res.err)
	assertion.Equal(t, res.tokens, []SemanticToken{
		{Line: 1, Character: 2, Length: 3, Type: "namespace"},
		{Line: 1, Character: 7, Length: 4, Type: "variable", Modifiers: []string{"definition", "readonly"}},
		{Line: 3, Character: 0, Length: 1, Type: "namespace"},
	})
}

func TestDocumentSymbols(t *testing.T) {
	c, s := newFakeClient(t)

	type result struct {
		symbols []DocumentSymbol
		err     error
	}
	done := make(chan result)
	go func() {
		symbols, err := c.DocumentSymbols(t.Context(), "/src/mono/main.go")
		done <- result{symbols, err}
	}()

	req := s.read(t)
	assertion.Equal[any](t, req["method"], "textDocument/documentSymbol")
	assertion.Equal[any](t, req["params"], map[string]any{"textDocument": map[string]any{"uri": "file:///src/mono/main.go"}})
	nameRange := func(line, start, end int) map[string]any {
		return map[string]any{"start": map[string]int{"line": line, "character": start}, "end": map[string]int{"line": line, "character": end}}
	}
	s.write(t, map[string]any{"jsonrpc": "2.0", "id": req["id"], "result": []any{
		map[string]any{"name": "Client", "kind": 23, "range": nameRange(2, 0, 30), "selectionRange": nameRange(2, 5, 11), "children": []any{
			map[string]any{"name": "cmd", "kind": 8, "range": nameRange(3, 1, 10), "selectionRange": nameRange(3, 1, 4)},
		}},
		map[string]any{"name": "(*Client).Close", "kind": 6, "range": nameRange(6, 0, 40), "selectionRange": nameRange(6, 18, 23)},
		map[string]any{"name": "unknown", "kind": 100, "range": nameRange(8, 0, 10), "selectionRange": nameRange(8, 4, 11)},
	}})

	res := <-done
	assertion.MustNoError(t, res.err)
	assertion.Equal(t, res.symbols, []DocumentSymbol{
		{Name: "Client", Kind: "struct", Line: 2, StartCharacter: 5, EndCharacter: 11, Children: []DocumentSymbol{
			{Name: "cmd", Kind: "field", Line: 3, StartCharacter: 1, EndCharacter: 4},
		}},
		{Name: "(*Client).Close", Kind: "method", Line: 6, StartCharacter: 18, EndCharacter: 23},
		{Name: "unknown", Line: 8, StartCharacter: 4, EndCharacter: 11},
	})
}

func TestParseLocations(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want []Location
	}{
		{name: "null", raw: `null`, want: nil},
		{
			name: "single location",
			raw:  `{"uri":"file:///a.go","range":{"start":{"line":1,"character":2},"end":{"line":1,"character":3}}}`,
			want: []Location{{Path: "/a.go", StartLine: 1, StartCharacter: 2, EndLine: 1, EndCharacter: 3}},
		},
		{
			name: "location link",
			raw: `[{"targetUri":"file:///b.go","targetRange":{"start":{"line":0,"character":0},"end":{"line":9,"character":1}},` +
				`"targetSelectionRange":{"start":{"line":4,"character":5},"end":{"line":4,"character":8}}}]`,
			want: []Location{{Path: "/b.go", StartLine: 4, StartCharacter: 5, EndLine: 4, EndCharacter: 8}},
		},
		{
			name: "not file",
			raw:  `[{"uri":"untitled:x","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}}]`,
			want: []Location{},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseLocations(json.RawMessage(tc.raw))
			assertion.MustNoError(t, err)
			assertion.Equal(t, got, tc.want)
		})
	}
}

package herdrcore

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"go.f110.dev/mono/go/testing/assertion"
)

type request struct {
	JSONRPC string         `json:"jsonrpc"`
	ID      uint64         `json:"id"`
	Method  string         `json:"method"`
	Params  map[string]any `json:"params"`
}

// startServer starts the fake herdr-core. handle returns the lines written after reading the request.
func startServer(t *testing.T, handle func(req *request) []string) (*Client, <-chan *request) {
	t.Helper()

	// The path of the unix socket is limited to about 100 bytes. t.TempDir() may be too long.
	dir, err := os.MkdirTemp("/tmp", "hc")
	assertion.MustNoError(t, err)
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "s")
	l, err := net.Listen("unix", sock)
	assertion.MustNoError(t, err)
	t.Cleanup(func() { l.Close() })

	reqs := make(chan *request, 10)
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				line, err := bufio.NewReader(conn).ReadBytes('\n')
				if err != nil {
					return
				}
				req := &request{}
				if err := json.Unmarshal(line, req); err != nil {
					return
				}
				reqs <- req
				for _, v := range handle(req) {
					if _, err := conn.Write([]byte(v + "\n")); err != nil {
						return
					}
				}
			}()
		}
	}()
	return NewClient(sock), reqs
}

func result(req *request, v string) string {
	return `{"jsonrpc":"2.0","id":` + strconv.FormatUint(req.ID, 10) + `,"result":` + v + `}`
}

func TestListTerminals(t *testing.T) {
	c, reqs := startServer(t, func(req *request) []string {
		return []string{result(req, `{"hidden_finished":0,"machines":[],"terminals":[{"address":"t1","argv":["claude"],"cwd":"/repo","state":"live","status":{"app":"claude-code","state":"working"},"title":"Claude Code","labels":{"herdr.space":"sp1"},"foreground":{"pid":10,"name":"claude","argv":["claude"],"cwd":"/repo/sub"}}]}`)}
	})

	terminals, err := c.ListTerminals(t.Context())
	assertion.MustNoError(t, err)
	assertion.MustLen(t, terminals, 1)
	assertion.Equal(t, terminals[0].Address, "t1")
	assertion.Equal(t, terminals[0].Status.State, "working")
	assertion.Equal(t, terminals[0].Labels["herdr.space"], "sp1")
	assertion.Equal(t, terminals[0].Foreground.Cwd, "/repo/sub")
	req := <-reqs
	assertion.Equal(t, req.JSONRPC, "2.0")
	assertion.Equal(t, req.Method, "terminal.list")
}

func TestRun(t *testing.T) {
	c, reqs := startServer(t, func(req *request) []string {
		return []string{result(req, `{"address":"t2","argv":["claude","--resume","s"],"cwd":"/repo","state":"live","status":null}`)}
	})

	terminal, err := c.Run(t.Context(), "claude-1", []string{"claude", "--resume", "s"}, "/repo", map[string]string{"herdr.space": "sp1"})
	assertion.MustNoError(t, err)
	assertion.Equal(t, terminal.Address, "t2")
	assertion.Nil(t, terminal.Status)
	req := <-reqs
	assertion.Equal(t, req.Method, "terminal.run")
	assertion.Equal(t, req.Params["name"], any("claude-1"))
	assertion.Equal(t, req.Params["argv"], any([]any{"claude", "--resume", "s"}))
	assertion.Equal(t, req.Params["cwd"], any("/repo"))
	assertion.Equal(t, req.Params["labels"], any(map[string]any{"herdr.space": "sp1"}))
	assertion.Equal(t, req.Params["no_parent"], any(true))
}

func TestRead(t *testing.T) {
	c, reqs := startServer(t, func(req *request) []string {
		return []string{result(req, `{"text":"hello","complete":true,"how":"screen"}`)}
	})

	text, err := c.Read(t.Context(), "t1", 0)
	assertion.MustNoError(t, err)
	assertion.Equal(t, text, "hello")
	req := <-reqs
	assertion.Equal(t, req.Method, "terminal.read")
	assertion.Equal(t, req.Params["terminal"], any("t1"))
	_, ok := req.Params["lines"]
	assertion.False(t, ok)
}

func TestGetDoc(t *testing.T) {
	c, reqs := startServer(t, func(req *request) []string {
		if req.Params["name"] == "empty" {
			return []string{result(req, `{"value":null,"version":0}`)}
		}
		return []string{result(req, `{"value":{"spaces":[{"id":"sp1"}]},"version":3}`)}
	})

	var doc struct {
		Spaces []struct {
			ID string `json:"id"`
		} `json:"spaces"`
	}
	assertion.MustNoError(t, c.GetDoc(t.Context(), "herdr-app", &doc))
	assertion.MustLen(t, doc.Spaces, 1)
	assertion.Equal(t, doc.Spaces[0].ID, "sp1")
	assertion.Equal(t, (<-reqs).Method, "doc.get")

	doc.Spaces = nil
	assertion.MustNoError(t, c.GetDoc(t.Context(), "empty", &doc))
	assertion.MustLen(t, doc.Spaces, 0)
}

func TestError(t *testing.T) {
	c, _ := startServer(t, func(req *request) []string {
		return []string{`{"jsonrpc":"2.0","id":` + strconv.FormatUint(req.ID, 10) + `,"error":{"code":-32000,"message":"no terminal \"t9\"","data":{"kind":"not_found"}}}`}
	})

	err := c.Send(t.Context(), "t9", "hello")
	assertion.MustError(t, err)
	var coreErr *Error
	assertion.True(t, errors.As(err, &coreErr))
	assertion.Equal(t, coreErr.Data.Kind, "not_found")
}

func TestSubscribe(t *testing.T) {
	c, reqs := startServer(t, func(req *request) []string {
		return []string{
			result(req, `{"channel":null,"seq":1,"terminals":[]}`),
			`{"jsonrpc":"2.0","method":"heartbeat","params":{}}`,
			`{"jsonrpc":"2.0","method":"event","params":{"seq":2,"terminal":"t1","type":"status","data":{}}}`,
		}
	})

	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var events []*Event
	for e, err := range c.Subscribe(ctx) {
		assertion.MustNoError(t, err)
		events = append(events, e)
		if len(events) == 2 {
			break
		}
	}
	assertion.MustLen(t, events, 2)
	assertion.Equal(t, events[0].Method, "heartbeat")
	assertion.Equal(t, events[1].Method, "event")
	assertion.Equal(t, (<-reqs).Method, "events.subscribe")
}

func TestAvailable(t *testing.T) {
	c, _ := startServer(t, func(req *request) []string { return nil })
	assertion.True(t, c.Available(t.Context()))
	assertion.False(t, NewClient(filepath.Join(t.TempDir(), "s")).Available(t.Context()))
}

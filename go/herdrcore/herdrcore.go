// Package herdrcore provides a client of the API of herdr-core (hc).
//
// herdr-core speaks JSON-RPC 2.0 with one message per line on the socket. A connection of events.subscribe keeps
// streaming the notifications after the response.
package herdrcore

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"iter"
	"net"
	"os"
	"path/filepath"
	"sync/atomic"

	"go.f110.dev/xerrors"
)

// Status is the report of the program by OSC 7501. State is one of idle, working, done, blocked and error.
type Status struct {
	App   string `json:"app"`
	State string `json:"state"`
}

type Foreground struct {
	PID  int      `json:"pid"`
	Name string   `json:"name"`
	Argv []string `json:"argv"`
	Cwd  string   `json:"cwd"`
}

type Terminal struct {
	Address    string            `json:"address"`
	Name       *string           `json:"name"`
	Argv       []string          `json:"argv"`
	Cwd        string            `json:"cwd"`
	State      string            `json:"state"`
	Status     *Status           `json:"status"`
	Title      string            `json:"title"`
	Labels     map[string]string `json:"labels"`
	Foreground *Foreground       `json:"foreground"`
}

// Event is the notification delivered by Subscribe. Method is one of event, heartbeat and missed. Params depends on
// Method.
type Event struct {
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

// Error is the error returned by herdr-core. Kind is the stable kind of the error (e.g. not_found).
type Error struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    struct {
		Kind string `json:"kind"`
	} `json:"data"`
}

func (e *Error) Error() string {
	return fmt.Sprintf("herdr-core: %s: %s", e.Data.Kind, e.Message)
}

type Client struct {
	socketPath string
	seq        atomic.Uint64
}

func NewClient(socketPath string) *Client {
	return &Client{socketPath: socketPath}
}

// DefaultSocketPath returns $HC_SOCKET or the socket of the default session under $XDG_STATE_HOME or ~/.local/state.
func DefaultSocketPath() (string, error) {
	if v := os.Getenv("HC_SOCKET"); v != "" {
		return v, nil
	}
	stateDir := os.Getenv("XDG_STATE_HOME")
	if stateDir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", xerrors.WithStack(err)
		}
		stateDir = filepath.Join(home, ".local", "state")
	}
	return filepath.Join(stateDir, "herdr-core", "default", "default.sock"), nil
}

// Available returns true if herdr-core is listening on the socket.
func (c *Client) Available(ctx context.Context) bool {
	var d net.Dialer
	conn, err := d.DialContext(ctx, "unix", c.socketPath)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

// ListTerminals returns the live terminals.
func (c *Client) ListTerminals(ctx context.Context) ([]*Terminal, error) {
	var res struct {
		Terminals []*Terminal `json:"terminals"`
	}
	if err := c.call(ctx, "terminal.list", struct{}{}, &res); err != nil {
		return nil, err
	}
	return res.Terminals, nil
}

func (c *Client) GetTerminal(ctx context.Context, terminal string) (*Terminal, error) {
	res := &Terminal{}
	if err := c.call(ctx, "terminal.get", map[string]any{"terminal": terminal}, res); err != nil {
		return nil, err
	}
	return res, nil
}

// Run starts argv in the new terminal. name is not given to herdr-core if it is empty.
func (c *Client) Run(ctx context.Context, name string, argv []string, cwd string, labels map[string]string) (*Terminal, error) {
	params := map[string]any{"argv": argv, "no_parent": true}
	if name != "" {
		params["name"] = name
	}
	if cwd != "" {
		params["cwd"] = cwd
	}
	if len(labels) > 0 {
		params["labels"] = labels
	}
	res := &Terminal{}
	if err := c.call(ctx, "terminal.run", params, res); err != nil {
		return nil, err
	}
	return res, nil
}

// Read returns the screen and the lines of the history above it. lines is ignored if it is zero.
func (c *Client) Read(ctx context.Context, terminal string, lines int) (string, error) {
	params := map[string]any{"terminal": terminal}
	if lines > 0 {
		params["lines"] = lines
	}
	var res struct {
		Text string `json:"text"`
	}
	if err := c.call(ctx, "terminal.read", params, &res); err != nil {
		return "", err
	}
	return res.Text, nil
}

// Send pastes text and presses Enter.
func (c *Client) Send(ctx context.Context, terminal, text string) error {
	return c.call(ctx, "terminal.send", map[string]any{"terminal": terminal, "text": text}, nil)
}

// Keys presses the named keys (e.g. enter, esc, up, ctrl+c).
func (c *Client) Keys(ctx context.Context, terminal string, keys []string) error {
	return c.call(ctx, "terminal.keys", map[string]any{"terminal": terminal, "keys": keys}, nil)
}

// Kill ends the program of the terminal.
func (c *Client) Kill(ctx context.Context, terminal string) error {
	return c.call(ctx, "terminal.kill", map[string]any{"terminal": terminal}, nil)
}

// GetDoc reads the JSON document into v. v is untouched if the document has never been written.
func (c *Client) GetDoc(ctx context.Context, name string, v any) error {
	var res struct {
		Value json.RawMessage `json:"value"`
	}
	if err := c.call(ctx, "doc.get", map[string]any{"name": name}, &res); err != nil {
		return err
	}
	if len(res.Value) == 0 || string(res.Value) == "null" {
		return nil
	}
	if err := json.Unmarshal(res.Value, v); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// Subscribe subscribes the changes of all terminals. The snapshot of the terminals in the response is not yielded.
// The iteration continues until ctx is canceled or the connection is closed.
func (c *Client) Subscribe(ctx context.Context) iter.Seq2[*Event, error] {
	return func(yield func(*Event, error) bool) {
		conn, r, err := c.request(ctx, "events.subscribe", struct{}{})
		if err != nil {
			yield(nil, err)
			return
		}
		defer conn.Close()
		if err := readResponse(r, nil); err != nil {
			yield(nil, err)
			return
		}

		stop := context.AfterFunc(ctx, func() { conn.Close() })
		defer stop()
		for {
			line, err := r.ReadBytes('\n')
			if err != nil {
				if ctx.Err() == nil {
					yield(nil, xerrors.WithStack(err))
				}
				return
			}
			e := &Event{}
			if err := json.Unmarshal(line, e); err != nil {
				if !yield(nil, xerrors.WithStack(err)) {
					return
				}
				continue
			}
			if !yield(e, nil) {
				return
			}
		}
	}
}

func (c *Client) call(ctx context.Context, method string, params, result any) error {
	conn, r, err := c.request(ctx, method, params)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()

	if err := readResponse(r, result); err != nil {
		if ctx.Err() != nil {
			return xerrors.WithStack(ctx.Err())
		}
		return err
	}
	return nil
}

func (c *Client) request(ctx context.Context, method string, params any) (net.Conn, *bufio.Reader, error) {
	var d net.Dialer
	conn, err := d.DialContext(ctx, "unix", c.socketPath)
	if err != nil {
		return nil, nil, xerrors.WithStack(err)
	}
	req := struct {
		JSONRPC string `json:"jsonrpc"`
		ID      uint64 `json:"id"`
		Method  string `json:"method"`
		Params  any    `json:"params"`
	}{JSONRPC: "2.0", ID: c.seq.Add(1), Method: method, Params: params}
	buf, err := json.Marshal(req)
	if err != nil {
		conn.Close()
		return nil, nil, xerrors.WithStack(err)
	}
	if _, err := conn.Write(append(buf, '\n')); err != nil {
		conn.Close()
		return nil, nil, xerrors.WithStack(err)
	}
	return conn, bufio.NewReader(conn), nil
}

func readResponse(r *bufio.Reader, result any) error {
	line, err := r.ReadBytes('\n')
	if err != nil {
		return xerrors.WithStack(err)
	}
	var res struct {
		Result json.RawMessage `json:"result"`
		Error  *Error          `json:"error"`
	}
	if err := json.Unmarshal(line, &res); err != nil {
		return xerrors.WithStack(err)
	}
	if res.Error != nil {
		return xerrors.WithStack(res.Error)
	}
	if result == nil {
		return nil
	}
	if err := json.Unmarshal(res.Result, result); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

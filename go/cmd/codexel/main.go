package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509/pkix"
	"database/sql"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"connectrpc.com/connect"
	"github.com/tailscale/hujson"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/certutil"
	"go.f110.dev/mono/go/claudecode"
	"go.f110.dev/mono/go/cli"
	"go.f110.dev/mono/go/cli/flag"
	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/codexel/database"
	"go.f110.dev/mono/go/codexel/pullrequest"
	"go.f110.dev/mono/go/codexel/review"
	"go.f110.dev/mono/go/codexel/server"
	"go.f110.dev/mono/go/codexel/static"
	"go.f110.dev/mono/go/fsm"
	"go.f110.dev/mono/go/herdr"
	"go.f110.dev/mono/go/herdrcore"
	"go.f110.dev/mono/go/logger"
)

const (
	mcpServerName      = "codexel"
	trailerHookScript  = "codexel-agent-trailer.zsh"
	sessionHookScript  = "codexel-agent-session.zsh"
	opencodePlugin     = "codexel-agent-session.js"
	piExtension        = "codexel-pi.ts"
	caValidity         = 10 * 365 * 24 * time.Hour
	serverCertValidity = 365 * 24 * time.Hour
	retryInterval      = time.Second
)

//go:embed codexel-agent-trailer.zsh codexel-agent-session.zsh codexel-agent-session.js codexel-pi.ts
var hookScripts embed.FS

// agents are the coding agents configured by setup. Setup configures each agent whose Binary is found in PATH. Check
// returns what Setup has not configured, what is older than the running Codexel and what can't be read.
var agents = []struct {
	Binary string
	Setup  func(ctx context.Context, home, mcpURL string) error
	Check  func(home, mcpURL string) []string
}{
	{Binary: "claude", Setup: setupClaude, Check: checkClaude},
	{Binary: "opencode", Setup: setupOpencode, Check: checkOpencode},
	{Binary: "pi", Setup: setupPi, Check: checkPi},
}

// claudeHooks are the hooks of Claude Code installed by setup. The script is run with Action as the argument if it is
// not empty. PostToolUseFailure is needed because PostToolUse is not called when the command exits with non-zero status
// even if it committed.
var claudeHooks = []struct{ Event, Matcher, Script, Action string }{
	{Event: "SessionStart", Matcher: "*", Script: sessionHookScript},
	{Event: "PreToolUse", Matcher: "Bash", Script: trailerHookScript, Action: "pre"},
	{Event: "PostToolUse", Matcher: "Bash", Script: trailerHookScript, Action: "post"},
	{Event: "PostToolUseFailure", Matcher: "Bash", Script: trailerHookScript, Action: "post"},
}

const (
	stateInit fsm.State = iota
	stateImportLegacyFiles
	stateStartServer
	stateShuttingDown
)

type command struct {
	*fsm.FSM

	Addr            string
	NoBrowser       bool
	HerdrSocket     string
	HerdrCoreSocket string
	Config          string
	IssueURL        string

	db               *sql.DB
	reviews          *review.Store
	pullRequests     *pullrequest.Store
	reviewDir        string
	pullRequestsPath string
	ca               *certutil.CA
	handler          http.Handler
	listener         net.Listener
	server           *http.Server
}

func newCommand() *command {
	c := &command{}
	c.FSM = fsm.NewFSM(
		map[fsm.State]fsm.StateFunc{
			stateInit:              c.init,
			stateImportLegacyFiles: c.importLegacyFiles,
			stateStartServer:       c.startServer,
			stateShuttingDown:      c.shuttingDown,
		},
		stateInit,
		stateShuttingDown,
	)
	c.FSM.CloseContext = func() (context.Context, context.CancelFunc) {
		return context.WithTimeout(context.Background(), 5*time.Second)
	}
	c.FSM.DisableErrorOutput = true
	return c
}

func (c *command) Flags(fs *flag.FlagSet) {
	fs.String("addr", "Listen address").Var(&c.Addr).Default("localhost:7480")
	fs.Bool("no-browser", "Don't open the browser").Var(&c.NoBrowser)
	fs.String("herdr-socket", "Path of the socket of herdr. If not specified, $HERDR_SOCKET_PATH or ~/.config/herdr/herdr.sock").Var(&c.HerdrSocket)
	fs.String("herdr-core-socket", "Path of the socket of herdr-core. If not specified, $HC_SOCKET or ~/.local/state/herdr-core/default/default.sock").Var(&c.HerdrCoreSocket)
	fs.String("config", "Path of the config file. If not specified, ~/.config/codexel/config.json").Var(&c.Config)
	fs.String("issue-url", "URL of the Web UI of the Issue tracker to link #N in the trailers to the ticket N (e.g. https://issue.example.com). If not specified, they are not linked").Var(&c.IssueURL)
}

// init opens the database and builds the handler of the server.
func (c *command) init(ctx context.Context) (fsm.State, error) {
	var err error
	socket := c.HerdrSocket
	if socket == "" {
		socket, err = herdr.DefaultSocketPath()
		if err != nil {
			return fsm.Error(err)
		}
	}
	coreSocket := c.HerdrCoreSocket
	if coreSocket == "" {
		coreSocket, err = herdrcore.DefaultSocketPath()
		if err != nil {
			return fsm.Error(err)
		}
	}
	confPath := c.Config
	if confPath == "" {
		confPath, err = config.DefaultPath()
		if err != nil {
			return fsm.Error(err)
		}
	}
	dbPath, err := database.DefaultPath()
	if err != nil {
		return fsm.Error(err)
	}
	c.reviewDir, err = review.LegacyDir()
	if err != nil {
		return fsm.Error(err)
	}
	c.pullRequestsPath, err = pullrequest.LegacyPath()
	if err != nil {
		return fsm.Error(err)
	}
	claudeProjectsDir, err := claudecode.DefaultProjectsDir()
	if err != nil {
		return fsm.Error(err)
	}
	caCert, caKey, err := caPaths()
	if err != nil {
		return fsm.Error(err)
	}
	c.ca, err = certutil.LoadCA(caCert, caKey)
	if err != nil {
		return fsm.Error(xerrors.WithMessage(err, "the CA is not found. Run codexel setup to create it"))
	}

	c.db, err = database.Open(ctx, dbPath)
	if err != nil {
		return fsm.Error(err)
	}
	c.reviews = review.NewStore(c.db)
	c.pullRequests = pullrequest.NewStore(c.db)

	missing := missingBinaries("herdr", "jj")
	for _, v := range missing {
		logger.Log.Warn("Binary is not found in PATH", slog.String("name", v))
	}
	u, err := serverURL(c.Addr)
	if err != nil {
		return fsm.Error(err)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	problems := checkAgents(home, u+"/mcp")
	for _, v := range problems {
		logger.Log.Warn("Not set up", slog.String("problem", v))
	}
	c.handler = server.New(herdr.NewClient(socket), herdrcore.NewClient(coreSocket), config.NewFile(confPath), c.reviews, c.pullRequests, static.FS(), claudeProjectsDir, missing, problems, c.IssueURL)
	return fsm.Next(stateImportLegacyFiles)
}

// importLegacyFiles moves the reviews and the pull requests saved as the files by the older versions to the database.
func (c *command) importLegacyFiles(ctx context.Context) (fsm.State, error) {
	if err := c.reviews.ImportFiles(ctx, c.reviewDir); err != nil {
		return fsm.Error(err)
	}
	if err := c.pullRequests.ImportFile(ctx, c.pullRequestsPath); err != nil {
		return fsm.Error(err)
	}
	return fsm.Next(stateStartServer)
}

// startServer serves the handler on --addr. The requests are canceled with ctx because Shutdown waits for the
// streaming requests (e.g. WatchAgents) which never finish by themselves.
// The server serves TLS with the certificate issued by the local CA so that the browser multiplexes the requests over
// HTTP/2. Over HTTP/1.1, the streams occupy the connections which the browser limits per host, and the other requests
// wait for them forever.
func (c *command) startServer(ctx context.Context) (fsm.State, error) {
	hosts := []string{"localhost", "127.0.0.1", "::1"}
	host, _, err := net.SplitHostPort(c.Addr)
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	if host != "" && !net.ParseIP(host).IsUnspecified() && !slices.Contains(hosts, host) {
		hosts = append(hosts, host)
	}
	cert, err := c.ca.IssueServerCertificate(hosts, serverCertValidity)
	if err != nil {
		return fsm.Error(err)
	}

	l, err := net.Listen("tcp", c.Addr)
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	u, err := serverURL(l.Addr().String())
	if err != nil {
		return fsm.Error(err)
	}
	c.listener = l
	c.server = &http.Server{
		Handler:     c.handler,
		BaseContext: func(net.Listener) context.Context { return ctx },
		TLSConfig:   &tls.Config{Certificates: []tls.Certificate{cert}},
	}
	go func() {
		if err := c.server.ServeTLS(l, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Log.Error("Failed to serve", logger.E(err))
			c.Shutdown()
		}
	}()
	logger.Log.Info("Start server", slog.String("addr", l.Addr().String()), slog.String("url", u))

	if !c.NoBrowser {
		if err := openBrowser(ctx, u); err != nil {
			logger.Log.Info("Failed to open the browser", logger.E(err))
		}
	}
	return fsm.Wait()
}

func (c *command) shuttingDown(ctx context.Context) (fsm.State, error) {
	if c.server != nil {
		if err := c.server.Shutdown(ctx); err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
	}
	if c.db != nil {
		if err := c.db.Close(); err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
	}
	return fsm.Finish()
}

// Setup creates the local CA and adds it to the trusted roots of the system, and configures the agents found in PATH to
// use the server listening on --addr. Adding the CA asks the password by sudo unless it is trusted already.
func (c *command) Setup(ctx context.Context) error {
	caCert, caKey, err := caPaths()
	if err != nil {
		return err
	}
	ca, err := certutil.LoadCA(caCert, caKey)
	if errors.Is(err, fs.ErrNotExist) {
		ca, err = certutil.NewCA(pkix.Name{CommonName: "Codexel local CA", Organization: []string{"Codexel"}}, caValidity)
		if err != nil {
			return err
		}
		if err := os.MkdirAll(filepath.Dir(caCert), 0755); err != nil {
			return xerrors.WithStack(err)
		}
		err = ca.Save(caCert, caKey)
	}
	if err != nil {
		return err
	}
	switch {
	case ca.Trusted():
	case runtime.GOOS == "darwin":
		if err := certutil.TrustInSystemKeychain(ctx, caCert); err != nil {
			return err
		}
	default:
		logger.Log.Warn("Add the CA to the trusted roots manually", slog.String("path", caCert))
	}

	u, err := serverURL(c.Addr)
	if err != nil {
		return err
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return xerrors.WithStack(err)
	}
	return setupAgents(ctx, home, u+"/mcp")
}

// orderedObject is the JSON object which keeps the order of the keys so that rewriting the settings of the user
// doesn't reorder them.
type orderedObject []struct {
	Key   string
	Value json.RawMessage
}

func (o *orderedObject) UnmarshalJSON(b []byte) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	if t, err := dec.Token(); err != nil {
		return xerrors.WithStack(err)
	} else if t != json.Delim('{') {
		return xerrors.New("not a JSON object")
	}
	*o = (*o)[:0]
	for dec.More() {
		t, err := dec.Token()
		if err != nil {
			return xerrors.WithStack(err)
		}
		var v json.RawMessage
		if err := dec.Decode(&v); err != nil {
			return xerrors.WithStack(err)
		}
		o.Set(t.(string), v)
	}
	return nil
}

func (o orderedObject) MarshalJSON() ([]byte, error) {
	buf := []byte{'{'}
	for i, v := range o {
		if i > 0 {
			buf = append(buf, ',')
		}
		k, err := marshalJSON(v.Key)
		if err != nil {
			return nil, err
		}
		buf = append(append(append(buf, k...), ':'), v.Value...)
	}
	return append(buf, '}'), nil
}

func (o orderedObject) Get(key string) json.RawMessage {
	for _, v := range o {
		if v.Key == key {
			return v.Value
		}
	}
	return nil
}

// Set replaces the value of key in place, or appends it if key doesn't exist.
func (o *orderedObject) Set(key string, value json.RawMessage) {
	for i, v := range *o {
		if v.Key == key {
			(*o)[i].Value = value
			return
		}
	}
	*o = append(*o, struct {
		Key   string
		Value json.RawMessage
	}{Key: key, Value: value})
}

// hookGroup is the entry of the event in hooks of the settings of Claude Code.
type hookGroup struct {
	Matcher string        `json:"matcher"`
	Hooks   []hookCommand `json:"hooks"`
}

type hookCommand struct {
	Type    string `json:"type"`
	Command string `json:"command"`
}

// missingBinaries returns the binaries which are not found in PATH.
func missingBinaries(names ...string) []string {
	var missing []string
	for _, v := range names {
		if _, err := exec.LookPath(v); err != nil {
			missing = append(missing, v)
		}
	}
	return missing
}

// caPaths returns the paths of the certificate and the private key of the CA of Codexel in ~/.config/codexel.
func caPaths() (string, string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", "", xerrors.WithStack(err)
	}
	dir := filepath.Join(home, ".config", "codexel")
	return filepath.Join(dir, "ca.pem"), filepath.Join(dir, "ca-key.pem"), nil
}

// serverURL returns the URL of the server listening on addr. The unspecified host is replaced with localhost because
// the browser and the agents connect from the same host.
func serverURL(addr string) (string, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	if host == "" || net.ParseIP(host).IsUnspecified() {
		host = "localhost"
	}
	return "https://" + net.JoinHostPort(host, port), nil
}

// setupAgents runs Setup of the agents whose binary is found in PATH.
func setupAgents(ctx context.Context, home, mcpURL string) error {
	found := false
	for _, a := range agents {
		if _, err := exec.LookPath(a.Binary); err != nil {
			logger.Log.Info("Skip the agent which is not found in PATH", slog.String("name", a.Binary))
			continue
		}
		found = true
		if err := a.Setup(ctx, home, mcpURL); err != nil {
			return err
		}
		logger.Log.Info("Set up the agent", slog.String("name", a.Binary))
	}
	if !found {
		logger.Log.Warn("No agent is found in PATH")
	}
	return nil
}

// checkAgents returns what setupAgents has not configured to the agents whose binary is found in PATH. Each problem is
// prefixed with the binary of the agent.
func checkAgents(home, mcpURL string) []string {
	var problems []string
	for _, a := range agents {
		if _, err := exec.LookPath(a.Binary); err != nil {
			continue
		}
		for _, v := range a.Check(home, mcpURL) {
			problems = append(problems, a.Binary+": "+v)
		}
	}
	return problems
}

// setupClaude registers the MCP to Claude Code and installs the hooks which add the Agent and Agent-Session trailers
// and label the terminal of herdr-core with the session.
func setupClaude(ctx context.Context, home, mcpURL string) error {
	if err := registerMCP(ctx, mcpURL); err != nil {
		return err
	}
	return installHooks(home)
}

// checkClaude returns the hook scripts which are not installed or outdated, the hooks which are not registered in
// ~/.claude/settings.json and the MCP which is not registered in ~/.claude.json. ~/.claude.json is read but not
// edited because Claude Code writes its internal state to it. The hooks are not checked if settings.json can't be read.
func checkClaude(home, mcpURL string) []string {
	problems := checkFiles(home, [2]string{".claude/hooks/" + trailerHookScript, trailerHookScript}, [2]string{".claude/hooks/" + sessionHookScript, sessionHookScript})

	var settings struct {
		Hooks map[string][]hookGroup `json:"hooks"`
	}
	buf, err := os.ReadFile(filepath.Join(home, ".claude", "settings.json"))
	if errors.Is(err, fs.ErrNotExist) {
		buf, err = []byte("{}"), nil
	}
	if err != nil {
		problems = append(problems, fmt.Sprintf("failed to read ~/.claude/settings.json: %v", err))
	} else if err := json.Unmarshal(buf, &settings); err != nil {
		problems = append(problems, fmt.Sprintf("failed to parse ~/.claude/settings.json: %v", err))
	} else {
		for _, a := range claudeHooks {
			command := claudeHookCommand(a.Script, a.Action)
			registered := slices.ContainsFunc(settings.Hooks[a.Event], func(g hookGroup) bool {
				return g.Matcher == a.Matcher && slices.ContainsFunc(g.Hooks, func(h hookCommand) bool { return h.Command == command })
			})
			if !registered {
				problems = append(problems, fmt.Sprintf("the hook of %s is not registered in ~/.claude/settings.json", a.Event))
			}
		}
	}
	return append(problems, checkMCP(home, ".claude.json", mcpURL, "mcpServers")...)
}

// setupOpencode registers the MCP to opencode globally and writes the plugin which exports the session ID for
// jj-trailer to ~/.config/opencode/plugins. Adding the MCP replaces the existing registration with the same name.
func setupOpencode(ctx context.Context, home, mcpURL string) error {
	cmd := exec.CommandContext(ctx, "opencode", "mcp", "add", "--global", "--url", mcpURL, mcpServerName)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return xerrors.WithStack(err)
	}

	dir := filepath.Join(home, ".config", "opencode", "plugins")
	if err := os.MkdirAll(dir, 0755); err != nil {
		return xerrors.WithStack(err)
	}
	plugin, err := hookScripts.ReadFile(opencodePlugin)
	if err != nil {
		return xerrors.WithStack(err)
	}
	if err := os.WriteFile(filepath.Join(dir, opencodePlugin), plugin, 0644); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// checkOpencode returns the plugin which is not installed or outdated and the MCP which is not registered in the global
// config. The global config is opencode.json if it exists or opencode.jsonc doesn't exist, otherwise opencode.jsonc, as
// opencode mcp add writes.
func checkOpencode(home, mcpURL string) []string {
	problems := checkFiles(home, [2]string{".config/opencode/plugins/" + opencodePlugin, opencodePlugin})
	conf := ".config/opencode/opencode.json"
	if _, err := os.Stat(filepath.Join(home, conf)); errors.Is(err, fs.ErrNotExist) {
		if _, err := os.Stat(filepath.Join(home, ".config/opencode/opencode.jsonc")); err == nil {
			conf = ".config/opencode/opencode.jsonc"
		}
	}
	return append(problems, checkMCP(home, conf, mcpURL, "mcp", "servers")...)
}

// setupPi registers the MCP to pi in the user level and writes the extension which labels the terminal of herdr-core
// with the session and adds the Agent and Agent-Session trailers to ~/.pi/agent/extensions/codexel. The extension runs
// the same trailer script as the hooks of Claude Code. Adding the MCP replaces the existing registration with the same
// name.
func setupPi(ctx context.Context, home, mcpURL string) error {
	cmd := exec.CommandContext(ctx, "pi", "mcp", "add", mcpServerName, "--url", mcpURL)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return xerrors.WithStack(err)
	}

	dir := filepath.Join(home, ".pi", "agent", "extensions", "codexel")
	if err := os.MkdirAll(dir, 0755); err != nil {
		return xerrors.WithStack(err)
	}
	for name, src := range map[string]string{"index.ts": piExtension, trailerHookScript: trailerHookScript} {
		buf, err := hookScripts.ReadFile(src)
		if err != nil {
			return xerrors.WithStack(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), buf, 0644); err != nil {
			return xerrors.WithStack(err)
		}
	}
	return nil
}

// checkPi returns the files of the extension which are not installed or outdated and the MCP which is not registered in
// ~/.pi/agent/mcp.json.
func checkPi(home, mcpURL string) []string {
	dir := ".pi/agent/extensions/codexel/"
	problems := checkFiles(home, [2]string{dir + "index.ts", piExtension}, [2]string{dir + trailerHookScript, trailerHookScript})
	return append(problems, checkMCP(home, ".pi/agent/mcp.json", mcpURL, "mcpServers")...)
}

// registerMCP registers u as the MCP server to Claude Code in the user scope. The existing registration is replaced so
// that the URL follows the current address. The error of the removal is ignored because it fails if the server is not
// registered, and the addition fails if the registration still remains.
func registerMCP(ctx context.Context, u string) error {
	_ = exec.CommandContext(ctx, "claude", "mcp", "remove", "--scope", "user", mcpServerName).Run()

	cmd := exec.CommandContext(ctx, "claude", "mcp", "add", "--transport", "http", "--scope", "user", mcpServerName, u)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// installHooks writes the hook scripts to ~/.claude/hooks and registers them in ~/.claude/settings.json. The existing
// registrations of the scripts are replaced so that running it again gives the same result. Claude Code has no command
// to register the hooks, so settings.json is edited directly keeping the other settings and the order of the keys.
func installHooks(home string) error {
	dir := filepath.Join(home, ".claude")
	if err := os.MkdirAll(filepath.Join(dir, "hooks"), 0755); err != nil {
		return xerrors.WithStack(err)
	}
	for _, name := range []string{trailerHookScript, sessionHookScript} {
		script, err := hookScripts.ReadFile(name)
		if err != nil {
			return xerrors.WithStack(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "hooks", name), script, 0755); err != nil {
			return xerrors.WithStack(err)
		}
	}

	path := filepath.Join(dir, "settings.json")
	var settings, hooks orderedObject
	buf, err := os.ReadFile(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
	case err != nil:
		return xerrors.WithStack(err)
	default:
		if err := json.Unmarshal(buf, &settings); err != nil {
			return xerrors.WithStack(err)
		}
	}
	if v := settings.Get("hooks"); v != nil {
		if err := json.Unmarshal(v, &hooks); err != nil {
			return xerrors.WithStack(err)
		}
	}
	for _, a := range claudeHooks {
		var groups []json.RawMessage
		if v := hooks.Get(a.Event); v != nil {
			if err := json.Unmarshal(v, &groups); err != nil {
				return xerrors.WithStack(err)
			}
		}
		var kept []json.RawMessage
		for _, g := range groups {
			var group hookGroup
			if err := json.Unmarshal(g, &group); err != nil {
				return xerrors.WithStack(err)
			}
			if !slices.ContainsFunc(group.Hooks, func(h hookCommand) bool { return strings.Contains(h.Command, "/.claude/hooks/"+a.Script) }) {
				kept = append(kept, g)
			}
		}
		g, err := marshalJSON(hookGroup{Matcher: a.Matcher, Hooks: []hookCommand{{Type: "command", Command: claudeHookCommand(a.Script, a.Action)}}})
		if err != nil {
			return err
		}
		v, err := marshalJSON(append(kept, g))
		if err != nil {
			return err
		}
		hooks.Set(a.Event, v)
	}
	v, err := marshalJSON(hooks)
	if err != nil {
		return err
	}
	settings.Set("hooks", v)
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(settings); err != nil {
		return xerrors.WithStack(err)
	}
	if err := os.WriteFile(path, out.Bytes(), 0644); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// claudeHookCommand returns the command of the hook of Claude Code which runs script in ~/.claude/hooks with action.
func claudeHookCommand(script, action string) string {
	command := fmt.Sprintf("zsh \"$HOME/.claude/hooks/%s\"", script)
	if action != "" {
		command += " " + action
	}
	return command
}

// checkFiles returns the files which are not installed or differ from the embedded ones. Each file is the pair of the
// path relative to home and the name in hookScripts. The file which can't be read is also the problem.
func checkFiles(home string, files ...[2]string) []string {
	var problems []string
	for _, f := range files {
		want, err := hookScripts.ReadFile(f[1])
		if err != nil {
			problems = append(problems, fmt.Sprintf("failed to read the embedded %s: %v", f[1], err))
			continue
		}
		got, err := os.ReadFile(filepath.Join(home, f[0]))
		switch {
		case errors.Is(err, fs.ErrNotExist):
			problems = append(problems, fmt.Sprintf("~/%s is not installed", f[0]))
		case err != nil:
			problems = append(problems, fmt.Sprintf("failed to read ~/%s: %v", f[0], err))
		case !bytes.Equal(got, want):
			problems = append(problems, fmt.Sprintf("~/%s is outdated", f[0]))
		}
	}
	return problems
}

// checkMCP returns the problem if the url of the MCP of Codexel in the config at path relative to home is not mcpURL.
// keys are the keys of the object of the MCP servers. The config which can't be read or parsed is also the problem. The
// config is parsed as JSONC because opencode allows the comments and the trailing commas.
func checkMCP(home, path, mcpURL string, keys ...string) []string {
	buf, err := os.ReadFile(filepath.Join(home, path))
	if errors.Is(err, fs.ErrNotExist) {
		return []string{fmt.Sprintf("the MCP is not registered in ~/%s", path)}
	} else if err != nil {
		return []string{fmt.Sprintf("failed to read ~/%s: %v", path, err)}
	}
	buf, err = hujson.Standardize(buf)
	if err != nil {
		return []string{fmt.Sprintf("failed to parse ~/%s: %v", path, err)}
	}
	v := json.RawMessage(buf)
	for _, k := range append(keys, mcpServerName) {
		var obj map[string]json.RawMessage
		if err := json.Unmarshal(v, &obj); err != nil {
			return []string{fmt.Sprintf("failed to parse ~/%s: %v", path, err)}
		}
		if v = obj[k]; v == nil {
			return []string{fmt.Sprintf("the MCP is not registered in ~/%s", path)}
		}
	}
	var server struct {
		URL string `json:"url"`
	}
	if err := json.Unmarshal(v, &server); err != nil {
		return []string{fmt.Sprintf("failed to parse ~/%s: %v", path, err)}
	}
	if server.URL != mcpURL {
		return []string{fmt.Sprintf("the MCP in ~/%s is %s, not %s", path, server.URL, mcpURL)}
	}
	return nil
}

// marshalJSON is json.Marshal without escaping HTML characters so that the settings of the user (e.g. "Bash(a && b)")
// are written as they were.
func marshalJSON(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, xerrors.WithStack(err)
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

// waitReview waits until a round after round is open, or the review is approved or discarded, and writes the
// review to w as JSON. The review is checked again after the reconnection so that the changes while the server was
// restarting are not missed. The error of the first connection is returned because the server may not be running.
func waitReview(ctx context.Context, w io.Writer, client api.ReviewServiceClient, reviewID string, round int) error {
	var r *api.Review
	connected := false
	wait := func() error {
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		stream, err := client.Watch(ctx, connect.NewRequest(&api.RequestWatchReviews{}))
		if err != nil {
			return xerrors.WithStack(err)
		}
		// The server sends the headers after subscribing, so no change is missed between Get and Receive.
		stream.ResponseHeader()
		res, err := client.Get(ctx, connect.NewRequest(api.RequestGetReview_builder{Id: new(reviewID)}.Build()))
		if err != nil {
			return xerrors.WithStack(err)
		}
		r = res.Msg.GetReview()
		if latest := len(r.GetRounds()); round < 1 || round > latest {
			return xerrors.NewfWithStack("round %d doesn't exist. The latest round is %d", round, latest)
		}
		connected = true
		for r.GetState() == api.ReviewState_REVIEW_STATE_FINISHED || r.GetState() == api.ReviewState_REVIEW_STATE_OPEN && len(r.GetRounds()) == round {
			if !stream.Receive() {
				if err := stream.Err(); err != nil {
					return xerrors.WithStack(err)
				}
				return xerrors.NewWithStack("the server closed the connection")
			}
			if v := stream.Msg().GetReview(); v.GetId() == reviewID {
				r = v
			}
		}
		return nil
	}
	for {
		err := wait()
		if err == nil {
			break
		}
		if !connected || ctx.Err() != nil || connect.CodeOf(err) == connect.CodeNotFound {
			return err
		}
		fmt.Fprintf(os.Stderr, "Reconnect to the server: %v\n", err)
		select {
		case <-time.After(retryInterval):
		case <-ctx.Done():
			return xerrors.WithStack(ctx.Err())
		}
	}

	type commit struct {
		ChangeID string `json:"change_id"`
		CommitID string `json:"commit_id"`
	}
	latest := r.GetRounds()[len(r.GetRounds())-1]
	commits := make([]commit, 0, len(latest.GetCommits()))
	for _, v := range latest.GetCommits() {
		commits = append(commits, commit{ChangeID: v.GetChangeId(), CommitID: v.GetCommitId()})
	}
	err := json.NewEncoder(w).Encode(struct {
		ReviewID string   `json:"review_id"`
		State    string   `json:"state"`
		Round    int32    `json:"round"`
		Commits  []commit `json:"commits"`
	}{ReviewID: r.GetId(), State: r.GetState().String(), Round: latest.GetNumber(), Commits: commits})
	if err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func openBrowser(ctx context.Context, u string) error {
	name := "xdg-open"
	if runtime.GOOS == "darwin" {
		name = "open"
	}
	if err := exec.CommandContext(ctx, name, u).Run(); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func main() {
	c := newCommand()
	cmd := &cli.Command{
		Use:   "codexel",
		Short: "Manage the coding agents and the repositories on the local host",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			return c.LoopContext(ctx)
		},
	}
	c.Flags(cmd.Flags())
	cmd.AddCommand(&cli.Command{
		Use:   "setup",
		Short: "Register the MCP of Codexel and install the hooks of the Agent and Agent-Session trailers and the session labels to the agents found in PATH",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			return c.Setup(ctx)
		},
	})
	var round int
	waitReviewCmd := &cli.Command{
		Use:   "wait-review",
		Short: "Wait until the next round of the review is started, or the review is approved or discarded, and print the review as JSON. The argument is the ID of the review",
		Run: func(ctx context.Context, _ *cli.Command, args []string) error {
			if len(args) != 1 {
				return xerrors.NewWithStack("the ID of the review is required")
			}
			u, err := serverURL(c.Addr)
			if err != nil {
				return err
			}
			return waitReview(ctx, os.Stdout, api.NewReviewServiceClient(http.DefaultClient, u), args[0], round)
		},
	}
	waitReviewCmd.Flags().Int("round", "Number of the reviewed round. If a later round is open already, the command exits immediately").Var(&round).Required()
	cmd.AddCommand(waitReviewCmd)

	if err := cmd.Execute(os.Args); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}

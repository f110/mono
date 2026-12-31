package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"

	"go.f110.dev/mono/go/certutil"
	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestServeOverHTTP2AndShutDown(t *testing.T) {
	assertion.MustNoError(t, logger.Init())
	c := newCommand()
	c.Addr = "127.0.0.1:0"
	c.NoBrowser = true
	// The handler keeps the response open until the request is canceled like WatchAgents.
	c.handler = http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		<-req.Context().Done()
	})
	ca, err := certutil.NewCA(pkix.Name{CommonName: "test CA"}, time.Hour)
	assertion.MustNoError(t, err)
	c.ca = ca
	roots := x509.NewCertPool()
	roots.AddCert(ca.Certificate())
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}, ForceAttemptHTTP2: true}}

	ctx, cancel := context.WithCancel(t.Context())
	_, err = c.startServer(ctx)
	assertion.MustNoError(t, err)

	res, err := client.Get("https://" + c.listener.Addr().String())
	assertion.MustNoError(t, err)
	defer res.Body.Close()
	assertion.Equal(t, res.ProtoMajor, 2)

	cancel()
	errCh := make(chan error, 1)
	go func() {
		_, err := c.shuttingDown(t.Context())
		errCh <- err
	}()
	select {
	case err := <-errCh:
		assertion.NoError(t, err)
	case <-time.After(time.Second):
		t.Fatal("shuttingDown did not return after the context was canceled")
	}
}

func TestMissingBinaries(t *testing.T) {
	dir := t.TempDir()
	assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, "jj"), nil, 0755))
	t.Setenv("PATH", dir)

	assertion.Equal(t, missingBinaries("herdr", "jj"), []string{"herdr"})
}

func TestServerURL(t *testing.T) {
	cases := []struct {
		addr string
		want string
	}{
		{addr: "localhost:7480", want: "https://localhost:7480"},
		{addr: "127.0.0.1:8080", want: "https://127.0.0.1:8080"},
		{addr: ":7480", want: "https://localhost:7480"},
		{addr: "0.0.0.0:7480", want: "https://localhost:7480"},
		{addr: "[::]:7480", want: "https://localhost:7480"},
		{addr: "[::1]:7480", want: "https://[::1]:7480"},
	}
	for _, tc := range cases {
		t.Run(tc.addr, func(t *testing.T) {
			got, err := serverURL(tc.addr)
			assertion.MustNoError(t, err)
			assertion.Equal(t, got, tc.want)
		})
	}

	_, err := serverURL("localhost")
	assertion.MustError(t, err)
}

func TestRegisterMCP(t *testing.T) {
	dir := t.TempDir()
	log := filepath.Join(dir, "log")
	stub := "#!/bin/sh\necho \"$@\" >> " + log + "\nif [ \"$2\" = remove ]; then exit 1; fi\n"
	assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, "claude"), []byte(stub), 0755))
	t.Setenv("PATH", dir)

	assertion.MustNoError(t, registerMCP(t.Context(), "http://localhost:7480/mcp"))
	buf, err := os.ReadFile(log)
	assertion.MustNoError(t, err)
	assertion.Equal(t, string(buf), "mcp remove --scope user codexel\nmcp add --transport http --scope user codexel http://localhost:7480/mcp\n")
}

func TestRegisterMCPFailsToAdd(t *testing.T) {
	dir := t.TempDir()
	assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, "claude"), []byte("#!/bin/sh\nexit 1\n"), 0755))
	t.Setenv("PATH", dir)

	assertion.MustError(t, registerMCP(t.Context(), "http://localhost:7480/mcp"))
}

func TestInstallHooks(t *testing.T) {
	home := t.TempDir()
	assertion.MustNoError(t, os.MkdirAll(filepath.Join(home, ".claude"), 0755))
	settings := `{
  "env": {"A": "a && b <c>"},
  "hooks": {
    "SessionStart": [{"matcher": "*", "hooks": [{"type": "command", "command": "bash herdr.sh session"}]}],
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "zsh \"$HOME/.claude/hooks/codexel-agent-trailer.zsh\" old"}]},
      {"matcher": "Edit", "hooks": [{"type": "command", "command": "other.sh"}]}
    ]
  },
  "model": "opus"
}
`
	assertion.MustNoError(t, os.WriteFile(filepath.Join(home, ".claude", "settings.json"), []byte(settings), 0644))

	assertion.MustNoError(t, installHooks(home))
	assertion.MustNoError(t, installHooks(home))

	for _, name := range []string{"codexel-agent-trailer.zsh", "codexel-agent-session.zsh"} {
		script, err := os.ReadFile(filepath.Join(home, ".claude", "hooks", name))
		assertion.MustNoError(t, err)
		want, err := hookScripts.ReadFile(name)
		assertion.MustNoError(t, err)
		assertion.Equal(t, script, want)
	}
	buf, err := os.ReadFile(filepath.Join(home, ".claude", "settings.json"))
	assertion.MustNoError(t, err)
	assertion.Equal(t, string(buf), `{
  "env": {
    "A": "a && b <c>"
  },
  "hooks": {
    "SessionStart": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "bash herdr.sh session"
          }
        ]
      },
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "zsh \"$HOME/.claude/hooks/codexel-agent-session.zsh\""
          }
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "Edit",
        "hooks": [
          {
            "type": "command",
            "command": "other.sh"
          }
        ]
      },
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "zsh \"$HOME/.claude/hooks/codexel-agent-trailer.zsh\" pre"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "zsh \"$HOME/.claude/hooks/codexel-agent-trailer.zsh\" post"
          }
        ]
      }
    ],
    "PostToolUseFailure": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "zsh \"$HOME/.claude/hooks/codexel-agent-trailer.zsh\" post"
          }
        ]
      }
    ]
  },
  "model": "opus"
}
`)
}

func TestInstallHooksWithoutSettings(t *testing.T) {
	home := t.TempDir()

	assertion.MustNoError(t, installHooks(home))

	buf, err := os.ReadFile(filepath.Join(home, ".claude", "settings.json"))
	assertion.MustNoError(t, err)
	var settings struct {
		Hooks map[string][]struct {
			Matcher string `json:"matcher"`
			Hooks   []struct {
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	assertion.MustNoError(t, json.Unmarshal(buf, &settings))
	assertion.Len(t, settings.Hooks, 4)
	assertion.Equal(t, settings.Hooks["SessionStart"][0].Hooks[0].Command, `zsh "$HOME/.claude/hooks/codexel-agent-session.zsh"`)
	assertion.Equal(t, settings.Hooks["PostToolUseFailure"][0].Hooks[0].Command, `zsh "$HOME/.claude/hooks/codexel-agent-trailer.zsh" post`)
}

func TestSetupAgents(t *testing.T) {
	assertion.MustNoError(t, logger.Init())
	cases := []struct {
		name     string
		binaries []string
		wantLog  string
	}{
		{name: "opencode", binaries: []string{"opencode"}, wantLog: "opencode mcp add --global --url http://localhost:7480/mcp codexel\n"},
		{
			name:     "claude and opencode",
			binaries: []string{"claude", "opencode"},
			wantLog: "claude mcp remove --scope user codexel\nclaude mcp add --transport http --scope user codexel http://localhost:7480/mcp\n" +
				"opencode mcp add --global --url http://localhost:7480/mcp codexel\n",
		},
		{name: "pi", binaries: []string{"pi"}, wantLog: "pi mcp add codexel --url http://localhost:7480/mcp\n"},
		{name: "none"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			home := t.TempDir()
			log := filepath.Join(dir, "log")
			for _, v := range tc.binaries {
				stub := "#!/bin/sh\necho " + v + " \"$@\" >> " + log + "\n"
				assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, v), []byte(stub), 0755))
			}
			t.Setenv("PATH", dir)

			assertion.MustNoError(t, setupAgents(t.Context(), home, "http://localhost:7480/mcp"))

			buf, err := os.ReadFile(log)
			if tc.wantLog == "" {
				assertion.True(t, os.IsNotExist(err))
			} else {
				assertion.MustNoError(t, err)
				assertion.Equal(t, string(buf), tc.wantLog)
			}
			_, err = os.Stat(filepath.Join(home, ".claude", "settings.json"))
			assertion.Equal(t, err == nil, slices.Contains(tc.binaries, "claude"))
			plugin, err := os.ReadFile(filepath.Join(home, ".config", "opencode", "plugins", "codexel-agent-session.js"))
			if slices.Contains(tc.binaries, "opencode") {
				assertion.MustNoError(t, err)
				want, err := hookScripts.ReadFile("codexel-agent-session.js")
				assertion.MustNoError(t, err)
				assertion.Equal(t, plugin, want)
			} else {
				assertion.True(t, os.IsNotExist(err))
			}
			for name, src := range map[string]string{"index.ts": "codexel-pi.ts", "codexel-agent-trailer.zsh": "codexel-agent-trailer.zsh"} {
				got, err := os.ReadFile(filepath.Join(home, ".pi", "agent", "extensions", "codexel", name))
				if slices.Contains(tc.binaries, "pi") {
					assertion.MustNoError(t, err)
					want, err := hookScripts.ReadFile(src)
					assertion.MustNoError(t, err)
					assertion.Equal(t, got, want)
				} else {
					assertion.True(t, os.IsNotExist(err))
				}
			}
		})
	}
}

func TestCheckAgents(t *testing.T) {
	assertion.MustNoError(t, logger.Init())
	const mcpURL = "http://localhost:7480/mcp"
	cases := []struct {
		name     string
		binaries []string
		setup    bool
		files    map[string]string
		want     []string
	}{
		{name: "none"},
		{
			name:     "not set up",
			binaries: []string{"claude", "opencode", "pi"},
			want: []string{
				"claude: ~/.claude/hooks/codexel-agent-trailer.zsh is not installed",
				"claude: ~/.claude/hooks/codexel-agent-session.zsh is not installed",
				"claude: the hook of SessionStart is not registered in ~/.claude/settings.json",
				"claude: the hook of PreToolUse is not registered in ~/.claude/settings.json",
				"claude: the hook of PostToolUse is not registered in ~/.claude/settings.json",
				"claude: the hook of PostToolUseFailure is not registered in ~/.claude/settings.json",
				"claude: the MCP is not registered in ~/.claude.json",
				"opencode: ~/.config/opencode/plugins/codexel-agent-session.js is not installed",
				"opencode: the MCP is not registered in ~/.config/opencode/opencode.json",
				"pi: ~/.pi/agent/extensions/codexel/index.ts is not installed",
				"pi: ~/.pi/agent/extensions/codexel/codexel-agent-trailer.zsh is not installed",
				"pi: the MCP is not registered in ~/.pi/agent/mcp.json",
			},
		},
		{
			name:     "set up",
			binaries: []string{"claude", "opencode", "pi"},
			setup:    true,
			files: map[string]string{
				".claude.json": `{"mcpServers": {"codexel": {"type": "http", "url": "http://localhost:7480/mcp"}}}`,
				".config/opencode/opencode.jsonc": `{
  // comment
  "mcp": {"servers": {"codexel": {"type": "remote", "url": "http://localhost:7480/mcp"}}},
}`,
				".pi/agent/mcp.json": `{"mcpServers": {"codexel": {"url": "http://localhost:7480/mcp"}}}`,
			},
		},
		{
			name:     "outdated",
			binaries: []string{"claude", "pi"},
			setup:    true,
			files: map[string]string{
				".claude/hooks/codexel-agent-session.zsh": "old",
				".claude.json":                          `{"mcpServers": {"codexel": {"type": "http", "url": "http://localhost:8080/mcp"}}}`,
				".pi/agent/extensions/codexel/index.ts": "old",
				".pi/agent/mcp.json":                    `{"mcpServers": {"codexel": {"url": "http://localhost:7480/mcp"}}}`,
				".claude/settings.json":                 `{"hooks": {"SessionStart": [{"matcher": "*", "hooks": [{"type": "command", "command": "zsh \"$HOME/.claude/hooks/codexel-agent-session.zsh\""}]}]}}`,
			},
			want: []string{
				"claude: ~/.claude/hooks/codexel-agent-session.zsh is outdated",
				"claude: the hook of PreToolUse is not registered in ~/.claude/settings.json",
				"claude: the hook of PostToolUse is not registered in ~/.claude/settings.json",
				"claude: the hook of PostToolUseFailure is not registered in ~/.claude/settings.json",
				"claude: the MCP in ~/.claude.json is http://localhost:8080/mcp, not http://localhost:7480/mcp",
				"pi: ~/.pi/agent/extensions/codexel/index.ts is outdated",
			},
		},
		{
			name:     "both configs of opencode",
			binaries: []string{"opencode"},
			setup:    true,
			files: map[string]string{
				".config/opencode/opencode.json":  `{"mcp": {"servers": {"codexel": {"type": "remote", "url": "http://localhost:7480/mcp"}}}}`,
				".config/opencode/opencode.jsonc": `{"model": "x"}`,
			},
		},
		{
			name:     "broken configs",
			binaries: []string{"claude", "opencode"},
			files: map[string]string{
				".claude.json":                    `{"mcpServers": {`,
				".claude/settings.json":           `{"hooks": `,
				".config/opencode/opencode.jsonc": ``,
			},
			want: []string{
				"claude: ~/.claude/hooks/codexel-agent-trailer.zsh is not installed",
				"claude: ~/.claude/hooks/codexel-agent-session.zsh is not installed",
				"claude: failed to parse ~/.claude/settings.json: unexpected end of JSON input",
				"claude: failed to parse ~/.claude.json: hujson: line 1, column 17: parsing value: unexpected EOF",
				"opencode: ~/.config/opencode/plugins/codexel-agent-session.js is not installed",
				"opencode: failed to parse ~/.config/opencode/opencode.jsonc: hujson: line 1, column 1: parsing value: unexpected EOF",
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			home := t.TempDir()
			for _, v := range tc.binaries {
				assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, v), []byte("#!/bin/sh\n"), 0755))
			}
			t.Setenv("PATH", dir)
			if tc.setup {
				assertion.MustNoError(t, setupAgents(t.Context(), home, mcpURL))
			}
			for name, content := range tc.files {
				assertion.MustNoError(t, os.MkdirAll(filepath.Dir(filepath.Join(home, name)), 0755))
				assertion.MustNoError(t, os.WriteFile(filepath.Join(home, name), []byte(content), 0644))
			}

			assertion.Equal(t, checkAgents(home, mcpURL), tc.want)
		})
	}
}

func TestSetupAgentsFailsToRegisterMCPToOpencode(t *testing.T) {
	assertion.MustNoError(t, logger.Init())
	dir := t.TempDir()
	assertion.MustNoError(t, os.WriteFile(filepath.Join(dir, "opencode"), []byte("#!/bin/sh\nexit 1\n"), 0755))
	t.Setenv("PATH", dir)

	assertion.MustError(t, setupAgents(t.Context(), t.TempDir(), "http://localhost:7480/mcp"))
}

// fakeReviewService returns the reviews of gets in order by Get, and sends the reviews of watches[n] to the nth client of
// Watch. The connection is closed after that except for the last one. The last review of gets is returned repeatedly.
type fakeReviewService struct {
	api.UnimplementedReviewServiceHandler

	gets    []*api.Review
	watches [][]*api.Review

	mu       sync.Mutex
	getCount int
	watchers int
}

func (s *fakeReviewService) Get(_ context.Context, _ *connect.Request[api.RequestGetReview]) (*connect.Response[api.ResponseGetReview], error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.gets) == 0 {
		return nil, connect.NewError(connect.CodeNotFound, errors.New("the review is not found"))
	}
	r := s.gets[min(s.getCount, len(s.gets)-1)]
	s.getCount++
	return connect.NewResponse(api.ResponseGetReview_builder{Review: r}.Build()), nil
}

func (s *fakeReviewService) Watch(ctx context.Context, _ *connect.Request[api.RequestWatchReviews], stream *connect.ServerStream[api.ResponseWatchReviews]) error {
	s.mu.Lock()
	n := s.watchers
	s.watchers++
	s.mu.Unlock()
	if err := stream.Send(nil); err != nil {
		return err
	}
	if n < len(s.watches) {
		for _, r := range s.watches[n] {
			if err := stream.Send(api.ResponseWatchReviews_builder{Review: r}.Build()); err != nil {
				return err
			}
		}
	}
	if n < len(s.watches)-1 {
		return nil
	}
	<-ctx.Done()
	return nil
}

func TestWaitReview(t *testing.T) {
	newReview := func(id string, state api.ReviewState, rounds int) *api.Review {
		r := api.Review_builder{Id: new(id), State: new(state)}
		for i := range rounds {
			r.Rounds = append(r.Rounds, api.ReviewRound_builder{
				Number:  new(int32(i + 1)),
				Commits: []*api.RoundCommit{api.RoundCommit_builder{ChangeId: new("kkkk"), CommitId: new(fmt.Sprintf("c%d", i+1))}.Build()},
			}.Build())
		}
		return r.Build()
	}
	open1 := newReview("01", api.ReviewState_REVIEW_STATE_OPEN, 1)
	open2 := newReview("01", api.ReviewState_REVIEW_STATE_OPEN, 2)
	finished := newReview("01", api.ReviewState_REVIEW_STATE_FINISHED, 1)
	finished2 := newReview("01", api.ReviewState_REVIEW_STATE_FINISHED, 2)
	open3 := newReview("01", api.ReviewState_REVIEW_STATE_OPEN, 3)
	approved := newReview("01", api.ReviewState_REVIEW_STATE_APPROVED, 1)
	discarded := newReview("01", api.ReviewState_REVIEW_STATE_DISCARDED, 1)
	other := newReview("02", api.ReviewState_REVIEW_STATE_OPEN, 2)
	const nextRound = `{"review_id":"01","state":"REVIEW_STATE_OPEN","round":2,"commits":[{"change_id":"kkkk","commit_id":"c2"}]}` + "\n"

	cases := []struct {
		name    string
		gets    []*api.Review
		watches [][]*api.Review
		round   int
		want    string
		wantErr bool
	}{
		{name: "the round is started before waiting", gets: []*api.Review{open2}, round: 1, want: nextRound},
		{name: "the round is started while waiting", gets: []*api.Review{open1}, watches: [][]*api.Review{{other, finished, open2}}, round: 1, want: nextRound},
		{
			name: "approved", gets: []*api.Review{open1}, watches: [][]*api.Review{{approved}}, round: 1,
			want: `{"review_id":"01","state":"REVIEW_STATE_APPROVED","round":1,"commits":[{"change_id":"kkkk","commit_id":"c1"}]}` + "\n",
		},
		{
			name: "discarded before waiting", gets: []*api.Review{discarded}, round: 1,
			want: `{"review_id":"01","state":"REVIEW_STATE_DISCARDED","round":1,"commits":[{"change_id":"kkkk","commit_id":"c1"}]}` + "\n",
		},
		{name: "the round is started while disconnected", gets: []*api.Review{open1, open2}, watches: [][]*api.Review{{finished}, {}}, round: 1, want: nextRound},
		{
			name: "the next round is finished already", gets: []*api.Review{finished2}, watches: [][]*api.Review{{open3}}, round: 1,
			want: `{"review_id":"01","state":"REVIEW_STATE_OPEN","round":3,"commits":[{"change_id":"kkkk","commit_id":"c3"}]}` + "\n",
		},
		{name: "the round doesn't exist", gets: []*api.Review{open1}, round: 2, wantErr: true},
		{name: "the review is not found", round: 1, wantErr: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			mux := http.NewServeMux()
			mux.Handle(api.NewReviewServiceHandler(&fakeReviewService{gets: tc.gets, watches: tc.watches}))
			srv := httptest.NewServer(mux)
			t.Cleanup(srv.Close)
			ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
			defer cancel()

			var out bytes.Buffer
			err := waitReview(ctx, &out, api.NewReviewServiceClient(srv.Client(), srv.URL), "01", tc.round)
			if tc.wantErr {
				assertion.MustError(t, err)
				assertion.NoError(t, ctx.Err())
				return
			}
			assertion.MustNoError(t, err)
			assertion.Equal(t, out.String(), tc.want)
		})
	}

	t.Run("the server is not running", func(t *testing.T) {
		srv := httptest.NewServer(http.NotFoundHandler())
		srv.Close()
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()

		assertion.MustError(t, waitReview(ctx, io.Discard, api.NewReviewServiceClient(http.DefaultClient, srv.URL), "01", 1))
		assertion.NoError(t, ctx.Err())
	})
}

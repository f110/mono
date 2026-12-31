// Package server provides the HTTP handler of Codexel which serves the API and the frontend.
package server

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"connectrpc.com/connect"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/claudecode"
	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/codexel/pullrequest"
	"go.f110.dev/mono/go/codexel/review"
	"go.f110.dev/mono/go/herdr"
	"go.f110.dev/mono/go/herdrcore"
	"go.f110.dev/mono/go/jujutsu"
	"go.f110.dev/mono/go/logger"
)

const (
	startAgentRetryInterval = 200 * time.Millisecond
	startAgentRetryTimeout  = 10 * time.Second
	transcriptPollInterval  = 500 * time.Millisecond

	// herdrAppDoc is the document of herdr-core where Herdr.app saves the spaces.
	herdrAppDoc = "herdr-app"
	// The labels of the terminal of herdr-core. Herdr.app shows the terminal in the space and the tab of the labels.
	// The hook of the agent sets the labels of the session of the agent.
	labelHerdrSpace        = "herdr.space"
	labelHerdrTab          = "herdr.tab"
	labelAgentSessionAgent = "agent_session.agent"
	labelAgentSessionValue = "agent_session.value"
)

// New returns the handler of the API and the frontend. The agents are operated through herdr-core if it is running,
// otherwise through herdr. claudeProjectsDir is the directory of the transcripts of Claude Code. MCP for the coding
// agents is served at /mcp. missingBinaries are the binaries not found at startup. setupProblems are what codexel setup
// has not configured at startup. issueURL is the URL of the Web UI of the Issue tracker to link the tickets.
func New(herdrClient *herdr.Client, coreClient *herdrcore.Client, conf *config.File, reviews *review.Store, pullRequests *pullrequest.Store, frontend fs.FS, claudeProjectsDir string, missingBinaries, setupProblems []string, issueURL string) http.Handler {
	mux := http.NewServeMux()
	reviewHandler := NewReviewHandler(conf, reviews, herdrClient, coreClient)
	mux.Handle(api.NewReviewServiceHandler(reviewHandler))
	mux.Handle("/mcp", NewMCPHandler(reviewHandler))
	mux.Handle(api.NewAgentServiceHandler(NewAgentHandler(herdrClient, coreClient, conf, reviews, claudeProjectsDir)))
	mux.Handle(api.NewRepositoryServiceHandler(NewRepositoryHandler(conf)))
	mux.Handle(api.NewPullRequestServiceHandler(NewPullRequestHandler(conf, pullRequests)))
	mux.Handle(api.NewSystemServiceHandler(NewSystemHandler(missingBinaries, setupProblems, issueURL)))
	mux.Handle("/", newFrontendHandler(frontend))
	return mux
}

// newFrontendHandler serves the files of the frontend. The other paths return index.html because the frontend has
// its own routes.
func newFrontendHandler(frontend fs.FS) http.Handler {
	fileServer := http.FileServerFS(frontend)
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		p := strings.TrimPrefix(req.URL.Path, "/")
		if p != "" {
			if _, err := fs.Stat(frontend, p); err == nil {
				fileServer.ServeHTTP(w, req)
				return
			}
		}
		http.ServeFileFS(w, req, frontend, "index.html")
	})
}

type AgentHandler struct {
	runtimes    *agentRuntimes
	config      *config.File
	reviews     *review.Store
	projectsDir string
}

var _ api.AgentServiceHandler = (*AgentHandler)(nil)

// NewAgentHandler returns the handler of the agents. reviews is used to prompt the agent which reviews the review.
// projectsDir is the directory of the transcripts of Claude Code.
func NewAgentHandler(herdrClient *herdr.Client, coreClient *herdrcore.Client, conf *config.File, reviews *review.Store, projectsDir string) *AgentHandler {
	return &AgentHandler{runtimes: &agentRuntimes{herdr: herdrClient, core: coreClient}, config: conf, reviews: reviews, projectsDir: projectsDir}
}

func (h *AgentHandler) List(ctx context.Context, _ *connect.Request[api.RequestListAgents]) (*connect.Response[api.ResponseListAgents], error) {
	agents, err := h.runtimes.get(ctx).ListAgents(ctx)
	if err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(api.ResponseListAgents_builder{Agents: agents}.Build()), nil
}

// Watch sends the agents every time the runtime notifies the change of the agents.
// The repositories where the agents work are opened before sending so that the client can see them by the agents.
func (h *AgentHandler) Watch(ctx context.Context, _ *connect.Request[api.RequestWatchAgents], stream *connect.ServerStream[api.ResponseWatchAgents]) error {
	for {
		rt := h.runtimes.get(ctx)
		agents, err := rt.ListAgents(ctx)
		if err != nil {
			return toConnectError(err)
		}
		cwds := make([]string, 0, len(agents))
		for _, v := range agents {
			cwds = append(cwds, v.GetCwd())
		}
		if err := openAgentRepositories(ctx, h.config, cwds, jujutsu.RepositoryRoot); err != nil {
			logger.Log.Info("Failed to open the repositories of the agents", logger.E(err))
		}
		if err := stream.Send(api.ResponseWatchAgents_builder{Agents: agents}.Build()); err != nil {
			return xerrors.WithStack(err)
		}

		if err := rt.WaitChange(ctx, agents); err != nil {
			return toConnectError(err)
		}
		if ctx.Err() != nil {
			return nil
		}
	}
}

func (h *AgentHandler) ReadOutput(ctx context.Context, req *connect.Request[api.RequestReadOutput]) (*connect.Response[api.ResponseReadOutput], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	text, err := h.runtimes.get(ctx).ReadOutput(ctx, req.Msg.GetPaneId(), int(req.Msg.GetLines()))
	if err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(api.ResponseReadOutput_builder{Text: new(text)}.Build()), nil
}

func (h *AgentHandler) SendPrompt(ctx context.Context, req *connect.Request[api.RequestSendPrompt]) (*connect.Response[api.ResponseSendPrompt], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	text := req.Msg.GetText()
	if (text == "") == (req.Msg.GetReviewId() == "") {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("either text or review_id is required"))
	}
	if req.Msg.GetReviewId() != "" {
		var err error
		_, text, err = reviewAgent(ctx, h.config, h.reviews, req.Msg.GetReviewId())
		if err != nil {
			return nil, err
		}
	}
	if err := h.runtimes.get(ctx).Prompt(ctx, req.Msg.GetPaneId(), text); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseSendPrompt{}), nil
}

func (h *AgentHandler) SendKeys(ctx context.Context, req *connect.Request[api.RequestSendKeys]) (*connect.Response[api.ResponseSendKeys], error) {
	if req.Msg.GetPaneId() == "" || len(req.Msg.GetKeys()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id and keys are required"))
	}
	if err := h.runtimes.get(ctx).SendKeys(ctx, req.Msg.GetPaneId(), req.Msg.GetKeys()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseSendKeys{}), nil
}

func (h *AgentHandler) Focus(ctx context.Context, req *connect.Request[api.RequestFocusAgent]) (*connect.Response[api.ResponseFocusAgent], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	if err := h.runtimes.get(ctx).Focus(ctx, req.Msg.GetPaneId()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseFocusAgent{}), nil
}

func (h *AgentHandler) ListWorkspaces(ctx context.Context, _ *connect.Request[api.RequestListWorkspaces]) (*connect.Response[api.ResponseListWorkspaces], error) {
	workspaces, err := h.runtimes.get(ctx).ListWorkspaces(ctx)
	if err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(api.ResponseListWorkspaces_builder{Workspaces: workspaces}.Build()), nil
}

func (h *AgentHandler) Start(ctx context.Context, req *connect.Request[api.RequestStartAgent]) (*connect.Response[api.ResponseStartAgent], error) {
	if req.Msg.GetKind() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("kind is required"))
	}
	name := req.Msg.GetName()
	if name == "" {
		name = agentName(req.Msg.GetKind())
	}
	cwd := req.Msg.GetCwd()
	var prompt string
	if req.Msg.GetReviewId() != "" {
		if cwd != "" {
			return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("cwd can't be given with review_id"))
		}
		var err error
		cwd, prompt, err = reviewAgent(ctx, h.config, h.reviews, req.Msg.GetReviewId())
		if err != nil {
			return nil, err
		}
	}

	agent, err := h.runtimes.get(ctx).Start(ctx, req.Msg.GetWorkspaceId(), cwd, name, req.Msg.GetKind(), req.Msg.GetArgs(), prompt)
	if err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(api.ResponseStartAgent_builder{Agent: agent}.Build()), nil
}

func (h *AgentHandler) Stop(ctx context.Context, req *connect.Request[api.RequestStopAgent]) (*connect.Response[api.ResponseStopAgent], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	if err := h.runtimes.get(ctx).Stop(ctx, req.Msg.GetPaneId()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseStopAgent{}), nil
}

// WatchTranscript reads the transcript of Claude Code in projectsDir periodically because Claude Code appends to it
// during the session.
func (h *AgentHandler) WatchTranscript(ctx context.Context, req *connect.Request[api.RequestWatchTranscript], stream *connect.ServerStream[api.ResponseWatchTranscript]) error {
	sessionID := req.Msg.GetSessionId()
	if sessionID == "" {
		return connect.NewError(connect.CodeInvalidArgument, errors.New("session_id is required"))
	}

	ticker := time.NewTicker(transcriptPollInterval)
	defer ticker.Stop()
	var transcript *claudecode.Transcript
	var title, lastPrompt string
	sent := false
	for {
		if transcript == nil {
			p, err := claudecode.FindTranscript(h.projectsDir, sessionID)
			if err != nil {
				return connect.NewError(connect.CodeInvalidArgument, err)
			}
			if p != "" {
				transcript = claudecode.NewTranscript(p)
			}
		}
		var entries []*claudecode.Entry
		newTitle, newLastPrompt := title, lastPrompt
		if transcript != nil {
			var err error
			entries, err = transcript.Update()
			if err != nil {
				return connect.NewError(connect.CodeInternal, err)
			}
			newTitle, newLastPrompt = transcript.Title(), transcript.LastPrompt()
		}

		if !sent || len(entries) > 0 || newTitle != title || newLastPrompt != lastPrompt {
			title, lastPrompt = newTitle, newLastPrompt
			res := api.ResponseWatchTranscript_builder{Title: new(title), LastPrompt: new(lastPrompt), Entries: toTranscriptEntries(entries)}.Build()
			if err := stream.Send(res); err != nil {
				return xerrors.WithStack(err)
			}
			sent = true
		}

		select {
		case <-ticker.C:
		case <-ctx.Done():
			return nil
		}
	}
}

// agentRuntime is the terminal multiplexer where the agents run. The agent is identified by pane_id of api.Agent.
type agentRuntime interface {
	ListAgents(ctx context.Context) ([]*api.Agent, error)
	ListWorkspaces(ctx context.Context) ([]*api.Workspace, error)
	// ReadOutput returns the output of the agent with lines of the history. lines is ignored if it is zero.
	ReadOutput(ctx context.Context, target string, lines int) (string, error)
	Prompt(ctx context.Context, target, text string) error
	SendKeys(ctx context.Context, target string, keys []string) error
	Focus(ctx context.Context, target string) error
	// Start starts the agent of kind in the new tab of the workspace, or in the new workspace if workspaceID is empty.
	// prompt is sent to the agent if it is not empty. What is created is closed if it fails.
	Start(ctx context.Context, workspaceID, cwd, name, kind string, args []string, prompt string) (*api.Agent, error)
	// Stop terminates the agent only if the agent is still running, so that the shell is not closed after the agent
	// has exited.
	Stop(ctx context.Context, target string) error
	// WaitChange blocks until the agents or the status of them are changed, or ctx is canceled.
	WaitChange(ctx context.Context, agents []*api.Agent) error
}

// agentRuntimes selects herdr-core if it is running, otherwise herdr. It is selected every time so that either of them
// can be started after Codexel.
type agentRuntimes struct {
	herdr *herdr.Client
	core  *herdrcore.Client
}

func (r *agentRuntimes) get(ctx context.Context) agentRuntime {
	if r.core.Available(ctx) {
		return &herdrCoreRuntime{client: r.core}
	}
	return &herdrRuntime{client: r.herdr}
}

type herdrRuntime struct {
	client *herdr.Client
}

var _ agentRuntime = (*herdrRuntime)(nil)

func (r *herdrRuntime) ListAgents(ctx context.Context) ([]*api.Agent, error) {
	agents, err := r.client.ListAgents(ctx)
	if err != nil {
		return nil, err
	}
	workspaces, err := r.workspaceLabels(ctx)
	if err != nil {
		return nil, err
	}
	res := make([]*api.Agent, 0, len(agents))
	for _, v := range agents {
		res = append(res, toAgent(v, workspaces))
	}
	return res, nil
}

func (r *herdrRuntime) ListWorkspaces(ctx context.Context) ([]*api.Workspace, error) {
	workspaces, err := r.client.ListWorkspaces(ctx)
	if err != nil {
		return nil, err
	}
	res := make([]*api.Workspace, 0, len(workspaces))
	for _, v := range workspaces {
		res = append(res, api.Workspace_builder{WorkspaceId: new(v.WorkspaceID), Label: new(v.Label)}.Build())
	}
	return res, nil
}

func (r *herdrRuntime) ReadOutput(ctx context.Context, target string, lines int) (string, error) {
	text, err := r.client.ReadAgent(ctx, target, herdr.ReadSourceRecent, herdr.ReadFormatANSI, lines)
	// herdr captures the history of the agent using the alternate screen by scrolling it, which is possible only
	// while the agent is idle. Fall back to the screen without the history.
	if herdrErr, ok := errors.AsType[*herdr.Error](err); ok && herdrErr.Code == "agent_not_idle" {
		text, err = r.client.ReadAgent(ctx, target, herdr.ReadSourceRecent, herdr.ReadFormatANSI, 0)
	}
	return text, err
}

func (r *herdrRuntime) Prompt(ctx context.Context, target, text string) error {
	return r.client.PromptAgent(ctx, target, text)
}

func (r *herdrRuntime) SendKeys(ctx context.Context, target string, keys []string) error {
	return r.client.SendKeys(ctx, target, keys)
}

func (r *herdrRuntime) Focus(ctx context.Context, target string) error {
	return r.client.FocusAgent(ctx, target)
}

// Start creates the pane and starts the agent in it. The server of herdr is started if it is not running when the
// workspace is created.
func (r *herdrRuntime) Start(ctx context.Context, workspaceID, cwd, name, kind string, args []string, prompt string) (*api.Agent, error) {
	pane, cleanup, err := r.createPane(ctx, workspaceID, cwd)
	if err != nil {
		return nil, err
	}
	agent, err := r.startAgent(ctx, name, kind, pane.PaneID, args)
	if err == nil && prompt != "" {
		err = r.client.PromptAgent(ctx, agent.PaneID, prompt)
	}
	if err != nil {
		if closeErr := cleanup(context.WithoutCancel(ctx)); closeErr != nil {
			logger.Log.Info("Failed to close the pane", slog.String("pane_id", pane.PaneID), logger.E(closeErr))
		}
		return nil, err
	}
	workspaces, err := r.workspaceLabels(ctx)
	if err != nil {
		return nil, err
	}
	return toAgent(agent, workspaces), nil
}

func (r *herdrRuntime) Stop(ctx context.Context, target string) error {
	agent, err := r.client.GetAgent(ctx, target)
	if err != nil {
		return err
	}
	return r.client.ClosePane(ctx, agent.PaneID)
}

// WaitChange waits for the change of the panes or the status of the agents. The status of the agents can be subscribed
// only per pane, so the subscription is created for the agents.
func (r *herdrRuntime) WaitChange(ctx context.Context, agents []*api.Agent) error {
	subs := []herdr.Subscription{{Type: "pane.created"}, {Type: "pane.closed"}, {Type: "pane.updated"}, {Type: "pane.agent_detected"}}
	for _, v := range agents {
		subs = append(subs, herdr.Subscription{Type: "pane.agent_status_changed", PaneID: v.GetPaneId()})
	}
	for _, err := range r.client.Subscribe(ctx, subs) {
		return err
	}
	return nil
}

// createPane creates the tab in the workspace, or the new workspace if workspaceID is empty. The server of herdr is
// started if it is not running when the workspace is created. It returns the function to close what it created.
func (r *herdrRuntime) createPane(ctx context.Context, workspaceID, cwd string) (*herdr.Pane, func(context.Context) error, error) {
	if workspaceID != "" {
		pane, err := r.client.CreateTab(ctx, workspaceID, cwd)
		if err != nil {
			return nil, nil, err
		}
		return pane, func(ctx context.Context) error { return r.client.CloseTab(ctx, pane.TabID) }, nil
	}

	pane, err := r.client.CreateWorkspace(ctx, cwd)
	if herdr.IsUnavailable(err) {
		if err := r.client.StartServer(ctx); err != nil {
			return nil, nil, err
		}
		pane, err = r.client.CreateWorkspace(ctx, cwd)
	}
	if err != nil {
		return nil, nil, err
	}
	return pane, func(ctx context.Context) error { return r.client.CloseWorkspace(ctx, pane.WorkspaceID) }, nil
}

// startAgent starts the agent in the pane. The shell of the new pane is not available for a while after the pane is
// created, so it retries while herdr returns agent_pane_busy.
func (r *herdrRuntime) startAgent(ctx context.Context, name, kind, paneID string, args []string) (*herdr.Agent, error) {
	deadline := time.Now().Add(startAgentRetryTimeout)
	for {
		agent, err := r.client.StartAgent(ctx, name, kind, paneID, args)
		if err == nil {
			return agent, nil
		}
		if herdrErr, ok := errors.AsType[*herdr.Error](err); !ok || herdrErr.Code != "agent_pane_busy" || time.Now().After(deadline) {
			return nil, err
		}
		select {
		case <-time.After(startAgentRetryInterval):
		case <-ctx.Done():
			return nil, xerrors.WithStack(ctx.Err())
		}
	}
}

func (r *herdrRuntime) workspaceLabels(ctx context.Context) (map[string]string, error) {
	workspaces, err := r.client.ListWorkspaces(ctx)
	if err != nil {
		return nil, err
	}
	labels := make(map[string]string, len(workspaces))
	for _, v := range workspaces {
		labels[v.WorkspaceID] = v.Label
	}
	return labels, nil
}

// herdrCoreRuntime runs the agents in the terminals of herdr-core. The agents are the terminals whose program reports
// the status. The workspaces are the spaces of Herdr.app, and the terminal is shown in Herdr.app by the labels of the
// space and the tab.
type herdrCoreRuntime struct {
	client *herdrcore.Client
}

var _ agentRuntime = (*herdrCoreRuntime)(nil)

func (r *herdrCoreRuntime) ListAgents(ctx context.Context) ([]*api.Agent, error) {
	terminals, err := r.client.ListTerminals(ctx)
	if err != nil {
		return nil, err
	}
	workspaces, err := r.ListWorkspaces(ctx)
	if err != nil {
		return nil, err
	}
	res := make([]*api.Agent, 0, len(terminals))
	for _, v := range terminals {
		if v.Status != nil {
			res = append(res, toCoreAgent(v, workspaces))
		}
	}
	return res, nil
}

// ListWorkspaces returns the spaces of Herdr.app. The space without the name is labeled by the folder.
func (r *herdrCoreRuntime) ListWorkspaces(ctx context.Context) ([]*api.Workspace, error) {
	var doc struct {
		Spaces []struct {
			ID     string `json:"id"`
			Name   string `json:"name"`
			Folder string `json:"folder"`
		} `json:"spaces"`
	}
	if err := r.client.GetDoc(ctx, herdrAppDoc, &doc); err != nil {
		return nil, err
	}
	res := make([]*api.Workspace, 0, len(doc.Spaces))
	for _, v := range doc.Spaces {
		label := v.Name
		if label == "" {
			label = v.Folder
		}
		res = append(res, api.Workspace_builder{WorkspaceId: new(v.ID), Label: new(label)}.Build())
	}
	return res, nil
}

func (r *herdrCoreRuntime) ReadOutput(ctx context.Context, target string, lines int) (string, error) {
	return r.client.Read(ctx, target, lines)
}

func (r *herdrCoreRuntime) Prompt(ctx context.Context, target, text string) error {
	return r.client.Send(ctx, target, text)
}

func (r *herdrCoreRuntime) SendKeys(ctx context.Context, target string, keys []string) error {
	return r.client.Keys(ctx, target, keys)
}

// Focus shows the agent in Herdr.app by herdr-app because herdr-core doesn't have the window.
func (*herdrCoreRuntime) Focus(ctx context.Context, target string) error {
	if out, err := exec.CommandContext(ctx, "herdr-app", "do", "agent.focus", "--terminal", target).CombinedOutput(); err != nil {
		return xerrors.WithMessage(err, strings.TrimSpace(string(out)))
	}
	return nil
}

// Start runs the command named kind in the new terminal. The terminal has the labels of the space and the new tab so
// that Herdr.app shows it. The new space is created by the unknown ID if workspaceID is empty.
func (r *herdrCoreRuntime) Start(ctx context.Context, workspaceID, cwd, name, kind string, args []string, prompt string) (*api.Agent, error) {
	if workspaceID == "" {
		workspaceID = newHerdrAppID("sp")
	}
	labels := map[string]string{labelHerdrSpace: workspaceID, labelHerdrTab: newHerdrAppID("tb")}
	terminal, err := r.client.Run(ctx, name, append([]string{kind}, args...), cwd, labels)
	if err != nil {
		return nil, err
	}
	if prompt != "" {
		if err := r.client.Send(ctx, terminal.Address, prompt); err != nil {
			if killErr := r.client.Kill(context.WithoutCancel(ctx), terminal.Address); killErr != nil {
				logger.Log.Info("Failed to kill the terminal", slog.String("terminal", terminal.Address), logger.E(killErr))
			}
			return nil, err
		}
	}
	workspaces, err := r.ListWorkspaces(ctx)
	if err != nil {
		return nil, err
	}
	return toCoreAgent(terminal, workspaces), nil
}

func (r *herdrCoreRuntime) Stop(ctx context.Context, target string) error {
	terminal, err := r.client.GetTerminal(ctx, target)
	if err != nil {
		return err
	}
	if terminal.Status == nil {
		return connect.NewError(connect.CodeNotFound, xerrors.Newf("no agent is running in %s", target))
	}
	return r.client.Kill(ctx, terminal.Address)
}

// WaitChange waits for the event of any terminal. The heartbeat is ignored.
func (r *herdrCoreRuntime) WaitChange(ctx context.Context, _ []*api.Agent) error {
	for e, err := range r.client.Subscribe(ctx) {
		if err != nil {
			return err
		}
		if e.Method != "heartbeat" {
			return nil
		}
	}
	return nil
}

// agentName returns the name of the new agent. The name of the agent must be unique in herdr.
func agentName(kind string) string {
	return kind + "-" + strconv.FormatInt(time.Now().UnixNano(), 36)
}

// newHerdrAppID returns the new ID of the space or the tab of Herdr.app in the same format as Herdr.app.
func newHerdrAppID(prefix string) string {
	b := make([]byte, 16)
	rand.Read(b)
	return prefix + hex.EncodeToString(b)
}

func toAgent(a *herdr.Agent, workspaceLabels map[string]string) *api.Agent {
	var sessionID string
	kind := a.Agent
	if a.AgentSession != nil {
		sessionID = a.AgentSession.Value
		if a.AgentSession.Agent != "" {
			kind = a.AgentSession.Agent
		}
	}
	return api.Agent_builder{
		PaneId:         new(a.PaneID),
		WorkspaceId:    new(a.WorkspaceID),
		WorkspaceLabel: new(workspaceLabels[a.WorkspaceID]),
		TabId:          new(a.TabID),
		Kind:           new(kind),
		SessionId:      new(sessionID),
		Status:         new(toAgentStatus(a.AgentStatus)),
		Cwd:            new(a.Cwd),
		Title:          new(a.TerminalTitleStripped),
		Focused:        new(a.Focused),
	}.Build()
}

// toCoreAgent converts the terminal of herdr-core. The kind and the session are the labels set by the hook of the
// agent. The kind is the app of the status if the hook doesn't set it. The status of herdr-core has the same words as
// herdr.
func toCoreAgent(t *herdrcore.Terminal, workspaces []*api.Workspace) *api.Agent {
	var status herdr.AgentStatus
	kind := t.Labels[labelAgentSessionAgent]
	if t.Status != nil {
		status = herdr.AgentStatus(t.Status.State)
		if kind == "" {
			kind = t.Status.App
		}
	}
	cwd := t.Cwd
	if t.Foreground != nil && t.Foreground.Cwd != "" {
		cwd = t.Foreground.Cwd
	}
	workspaceID := t.Labels[labelHerdrSpace]
	var workspaceLabel string
	for _, v := range workspaces {
		if v.GetWorkspaceId() == workspaceID {
			workspaceLabel = v.GetLabel()
		}
	}
	return api.Agent_builder{
		PaneId:         new(t.Address),
		WorkspaceId:    new(workspaceID),
		WorkspaceLabel: new(workspaceLabel),
		TabId:          new(t.Labels[labelHerdrTab]),
		Kind:           new(kind),
		SessionId:      new(t.Labels[labelAgentSessionValue]),
		Status:         new(toAgentStatus(status)),
		Cwd:            new(cwd),
		Title:          new(t.Title),
		Focused:        new(false),
	}.Build()
}

func toAgentStatus(s herdr.AgentStatus) api.AgentStatus {
	switch s {
	case herdr.AgentStatusIdle:
		return api.AgentStatus_AGENT_STATUS_IDLE
	case herdr.AgentStatusWorking:
		return api.AgentStatus_AGENT_STATUS_WORKING
	case herdr.AgentStatusBlocked:
		return api.AgentStatus_AGENT_STATUS_BLOCKED
	case herdr.AgentStatusDone:
		return api.AgentStatus_AGENT_STATUS_DONE
	default:
		return api.AgentStatus_AGENT_STATUS_UNKNOWN
	}
}

func toTranscriptEntries(entries []*claudecode.Entry) []*api.TranscriptEntry {
	res := make([]*api.TranscriptEntry, 0, len(entries))
	for _, v := range entries {
		var usage *api.TranscriptUsage
		if v.Usage != nil {
			usage = api.TranscriptUsage_builder{
				InputTokens:              new(v.Usage.InputTokens),
				OutputTokens:             new(v.Usage.OutputTokens),
				CacheReadInputTokens:     new(v.Usage.CacheReadInputTokens),
				CacheCreationInputTokens: new(v.Usage.CacheCreationInputTokens),
			}.Build()
		}
		res = append(res, api.TranscriptEntry_builder{
			Kind:      new(toTranscriptEntryKind(v.Kind)),
			Time:      new(v.Time.UnixMilli()),
			Text:      new(v.Text),
			ToolName:  new(v.ToolName),
			ToolUseId: new(v.ToolUseID),
			IsError:   new(v.IsError),
			Usage:     usage,
		}.Build())
	}
	return res
}

func toTranscriptEntryKind(k claudecode.EntryKind) api.TranscriptEntryKind {
	switch k {
	case claudecode.EntryKindUserPrompt:
		return api.TranscriptEntryKind_TRANSCRIPT_ENTRY_KIND_USER_PROMPT
	case claudecode.EntryKindAssistantText:
		return api.TranscriptEntryKind_TRANSCRIPT_ENTRY_KIND_ASSISTANT_TEXT
	case claudecode.EntryKindToolUse:
		return api.TranscriptEntryKind_TRANSCRIPT_ENTRY_KIND_TOOL_USE
	case claudecode.EntryKindToolResult:
		return api.TranscriptEntryKind_TRANSCRIPT_ENTRY_KIND_TOOL_RESULT
	default:
		return api.TranscriptEntryKind_TRANSCRIPT_ENTRY_KIND_UNSPECIFIED
	}
}

func toConnectError(err error) error {
	if connectErr, ok := errors.AsType[*connect.Error](err); ok {
		return connectErr
	}
	if coreErr, ok := errors.AsType[*herdrcore.Error](err); ok {
		switch coreErr.Data.Kind {
		case "not_found":
			return connect.NewError(connect.CodeNotFound, err)
		case "invalid_params", "name_taken":
			return connect.NewError(connect.CodeInvalidArgument, err)
		}
		return connect.NewError(connect.CodeUnknown, err)
	}
	if herdrErr, ok := errors.AsType[*herdr.Error](err); ok {
		switch {
		case strings.HasSuffix(herdrErr.Code, "_not_found"):
			return connect.NewError(connect.CodeNotFound, err)
		case herdrErr.Code == "invalid_request":
			return connect.NewError(connect.CodeInvalidArgument, err)
		}
		return connect.NewError(connect.CodeUnknown, err)
	}
	if _, ok := errors.AsType[*net.OpError](err); ok {
		return connect.NewError(connect.CodeUnavailable, err)
	}
	return connect.NewError(connect.CodeInternal, err)
}

type SystemHandler struct {
	missingBinaries []string
	setupProblems   []string
	issueURL        string
}

var _ api.SystemServiceHandler = (*SystemHandler)(nil)

func NewSystemHandler(missingBinaries, setupProblems []string, issueURL string) *SystemHandler {
	return &SystemHandler{missingBinaries: missingBinaries, setupProblems: setupProblems, issueURL: issueURL}
}

func (h *SystemHandler) GetStatus(_ context.Context, _ *connect.Request[api.RequestGetStatus]) (*connect.Response[api.ResponseGetStatus], error) {
	return connect.NewResponse(api.ResponseGetStatus_builder{MissingBinaries: h.missingBinaries, SetupProblems: h.setupProblems, IssueUrl: new(h.issueURL)}.Build()), nil
}

// Package server provides the HTTP handler of Codexel which serves the API and the frontend.
package server

import (
	"context"
	"errors"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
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
	"go.f110.dev/mono/go/jujutsu"
	"go.f110.dev/mono/go/logger"
)

// New returns the handler of the API and the frontend. claudeProjectsDir is the directory of the transcripts of Claude
// Code. MCP for the coding agents is served at /mcp. missingBinaries are the binaries not found at startup. issueURL is
// the URL of the Web UI of the Issue tracker to link the tickets.
func New(herdrClient *herdr.Client, conf *config.File, reviews *review.Store, pullRequests *pullrequest.Store, frontend fs.FS, claudeProjectsDir string, missingBinaries []string, issueURL string) http.Handler {
	mux := http.NewServeMux()
	reviewHandler := NewReviewHandler(conf, reviews, herdrClient)
	mux.Handle(api.NewReviewServiceHandler(reviewHandler))
	mux.Handle("/mcp", NewMCPHandler(reviewHandler))
	mux.Handle(api.NewAgentServiceHandler(NewAgentHandler(herdrClient, conf, reviews, claudeProjectsDir)))
	mux.Handle(api.NewRepositoryServiceHandler(NewRepositoryHandler(conf)))
	mux.Handle(api.NewPullRequestServiceHandler(NewPullRequestHandler(conf, pullRequests)))
	mux.Handle(api.NewSystemServiceHandler(NewSystemHandler(missingBinaries, issueURL)))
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
	herdr       *herdr.Client
	config      *config.File
	reviews     *review.Store
	projectsDir string
}

var _ api.AgentServiceHandler = (*AgentHandler)(nil)

// NewAgentHandler returns the handler of the agents. reviews is used to start the agent which reviews the review.
// projectsDir is the directory of the transcripts of Claude Code.
func NewAgentHandler(c *herdr.Client, conf *config.File, reviews *review.Store, projectsDir string) *AgentHandler {
	return &AgentHandler{herdr: c, config: conf, reviews: reviews, projectsDir: projectsDir}
}

func (h *AgentHandler) List(ctx context.Context, _ *connect.Request[api.RequestListAgents]) (*connect.Response[api.ResponseListAgents], error) {
	agents, _, err := h.listAgents(ctx)
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseListAgents_builder{Agents: agents}.Build()), nil
}

// Watch sends the agents every time herdr notifies the change of the panes or the status of the agents.
// The status of the agents can be subscribed only per pane, so the subscription is recreated after every change.
// The repositories where the agents work are opened before sending so that the client can see them by the agents.
func (h *AgentHandler) Watch(ctx context.Context, _ *connect.Request[api.RequestWatchAgents], stream *connect.ServerStream[api.ResponseWatchAgents]) error {
	for {
		agents, panes, err := h.listAgents(ctx)
		if err != nil {
			return err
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

		subs := []herdr.Subscription{{Type: "pane.created"}, {Type: "pane.closed"}, {Type: "pane.updated"}, {Type: "pane.agent_detected"}}
		for _, v := range panes {
			subs = append(subs, herdr.Subscription{Type: "pane.agent_status_changed", PaneID: v})
		}
		for _, err := range h.herdr.Subscribe(ctx, subs) {
			if err != nil {
				return toConnectError(err)
			}
			break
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
	text, err := h.herdr.ReadAgent(ctx, req.Msg.GetPaneId(), herdr.ReadSourceRecent, herdr.ReadFormatANSI, int(req.Msg.GetLines()))
	// herdr captures the history of the agent using the alternate screen by scrolling it, which is possible only
	// while the agent is idle. Fall back to the screen without the history.
	if herdrErr, ok := errors.AsType[*herdr.Error](err); ok && herdrErr.Code == "agent_not_idle" {
		text, err = h.herdr.ReadAgent(ctx, req.Msg.GetPaneId(), herdr.ReadSourceRecent, herdr.ReadFormatANSI, 0)
	}
	if err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(api.ResponseReadOutput_builder{Text: new(text)}.Build()), nil
}

func (h *AgentHandler) SendPrompt(ctx context.Context, req *connect.Request[api.RequestSendPrompt]) (*connect.Response[api.ResponseSendPrompt], error) {
	if req.Msg.GetPaneId() == "" || req.Msg.GetText() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id and text are required"))
	}
	if err := h.herdr.PromptAgent(ctx, req.Msg.GetPaneId(), req.Msg.GetText()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseSendPrompt{}), nil
}

func (h *AgentHandler) SendKeys(ctx context.Context, req *connect.Request[api.RequestSendKeys]) (*connect.Response[api.ResponseSendKeys], error) {
	if req.Msg.GetPaneId() == "" || len(req.Msg.GetKeys()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id and keys are required"))
	}
	if err := h.herdr.SendKeys(ctx, req.Msg.GetPaneId(), req.Msg.GetKeys()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseSendKeys{}), nil
}

func (h *AgentHandler) Focus(ctx context.Context, req *connect.Request[api.RequestFocusAgent]) (*connect.Response[api.ResponseFocusAgent], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	if err := h.herdr.FocusAgent(ctx, req.Msg.GetPaneId()); err != nil {
		return nil, toConnectError(err)
	}
	return connect.NewResponse(&api.ResponseFocusAgent{}), nil
}

func (h *AgentHandler) ListWorkspaces(ctx context.Context, _ *connect.Request[api.RequestListWorkspaces]) (*connect.Response[api.ResponseListWorkspaces], error) {
	workspaces, err := h.herdr.ListWorkspaces(ctx)
	if err != nil {
		return nil, toConnectError(err)
	}
	res := make([]*api.Workspace, 0, len(workspaces))
	for _, v := range workspaces {
		res = append(res, api.Workspace_builder{WorkspaceId: new(v.WorkspaceID), Label: new(v.Label)}.Build())
	}
	return connect.NewResponse(api.ResponseListWorkspaces_builder{Workspaces: res}.Build()), nil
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

	pane, cleanup, err := createPane(ctx, h.herdr, req.Msg.GetWorkspaceId(), cwd)
	if err != nil {
		return nil, toConnectError(err)
	}
	agent, err := startAgent(ctx, h.herdr, name, req.Msg.GetKind(), pane.PaneID, req.Msg.GetArgs())
	if err == nil && prompt != "" {
		err = h.herdr.PromptAgent(ctx, agent.PaneID, prompt)
	}
	if err != nil {
		if closeErr := cleanup(context.WithoutCancel(ctx)); closeErr != nil {
			logger.Log.Info("Failed to close the pane", slog.String("pane_id", pane.PaneID), logger.E(closeErr))
		}
		return nil, toConnectError(err)
	}
	workspaces, err := workspaceLabels(ctx, h.herdr)
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseStartAgent_builder{Agent: toAgent(agent, workspaces)}.Build()), nil
}

// Stop closes the pane only if the agent is still running in it, so that the shell is not closed after the agent has
// exited.
func (h *AgentHandler) Stop(ctx context.Context, req *connect.Request[api.RequestStopAgent]) (*connect.Response[api.ResponseStopAgent], error) {
	if req.Msg.GetPaneId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("pane_id is required"))
	}
	agent, err := h.herdr.GetAgent(ctx, req.Msg.GetPaneId())
	if err != nil {
		return nil, toConnectError(err)
	}
	if err := h.herdr.ClosePane(ctx, agent.PaneID); err != nil {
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

// createPane creates the tab in the workspace, or the new workspace if workspaceID is empty. The server of herdr is
// started if it is not running when the workspace is created. It returns the function to close what it created.
func createPane(ctx context.Context, c *herdr.Client, workspaceID, cwd string) (*herdr.Pane, func(context.Context) error, error) {
	if workspaceID != "" {
		pane, err := c.CreateTab(ctx, workspaceID, cwd)
		if err != nil {
			return nil, nil, err
		}
		return pane, func(ctx context.Context) error { return c.CloseTab(ctx, pane.TabID) }, nil
	}

	pane, err := c.CreateWorkspace(ctx, cwd)
	if herdr.IsUnavailable(err) {
		if err := c.StartServer(ctx); err != nil {
			return nil, nil, err
		}
		pane, err = c.CreateWorkspace(ctx, cwd)
	}
	if err != nil {
		return nil, nil, err
	}
	return pane, func(ctx context.Context) error { return c.CloseWorkspace(ctx, pane.WorkspaceID) }, nil
}

const (
	startAgentRetryInterval = 200 * time.Millisecond
	startAgentRetryTimeout  = 10 * time.Second
	transcriptPollInterval  = 500 * time.Millisecond
)

// startAgent starts the agent in the pane. The shell of the new pane is not available for a while after the pane is
// created, so it retries while herdr returns agent_pane_busy.
func startAgent(ctx context.Context, c *herdr.Client, name, kind, paneID string, args []string) (*herdr.Agent, error) {
	deadline := time.Now().Add(startAgentRetryTimeout)
	for {
		agent, err := c.StartAgent(ctx, name, kind, paneID, args)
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

// agentName returns the name of the new agent. The name of the agent must be unique in herdr.
func agentName(kind string) string {
	return kind + "-" + strconv.FormatInt(time.Now().UnixNano(), 36)
}

// listAgents returns the agents and the panes of them.
func (h *AgentHandler) listAgents(ctx context.Context) ([]*api.Agent, []string, error) {
	agents, err := h.herdr.ListAgents(ctx)
	if err != nil {
		return nil, nil, toConnectError(err)
	}
	workspaces, err := workspaceLabels(ctx, h.herdr)
	if err != nil {
		return nil, nil, err
	}
	res := make([]*api.Agent, 0, len(agents))
	panes := make([]string, 0, len(agents))
	for _, v := range agents {
		res = append(res, toAgent(v, workspaces))
		panes = append(panes, v.PaneID)
	}
	return res, panes, nil
}

func workspaceLabels(ctx context.Context, c *herdr.Client) (map[string]string, error) {
	workspaces, err := c.ListWorkspaces(ctx)
	if err != nil {
		return nil, toConnectError(err)
	}
	labels := make(map[string]string, len(workspaces))
	for _, v := range workspaces {
		labels[v.WorkspaceID] = v.Label
	}
	return labels, nil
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
	issueURL        string
}

var _ api.SystemServiceHandler = (*SystemHandler)(nil)

func NewSystemHandler(missingBinaries []string, issueURL string) *SystemHandler {
	return &SystemHandler{missingBinaries: missingBinaries, issueURL: issueURL}
}

func (h *SystemHandler) GetStatus(_ context.Context, _ *connect.Request[api.RequestGetStatus]) (*connect.Response[api.ResponseGetStatus], error) {
	return connect.NewResponse(api.ResponseGetStatus_builder{MissingBinaries: h.missingBinaries, IssueUrl: new(h.issueURL)}.Build()), nil
}

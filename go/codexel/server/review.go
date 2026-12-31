package server

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"path"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"text/template"
	"time"

	"connectrpc.com/connect"
	"github.com/go-enry/go-enry/v2"
	"go.f110.dev/xerrors"
	"golang.org/x/sync/errgroup"

	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/codexel/review"
	"go.f110.dev/mono/go/git"
	"go.f110.dev/mono/go/herdr"
	"go.f110.dev/mono/go/herdrcore"
	"go.f110.dev/mono/go/jujutsu"
)

const (
	// reviewPromptPath is the path of the prompt of the agent which reviews the changes. It is read at reviewPromptRevision.
	reviewPromptPath     = ".codexel/review.md"
	reviewPromptRevision = "trunk()"

	// watchBufferSize is the number of the reviews which wait for being sent to the client of Watch. The following reviews
	// are dropped so that the slow client doesn't block the operations of the review.
	watchBufferSize = 16

	// reviewerPrompt is the template of the prompt to the agent which reviews the changes of the latest round.
	reviewerPrompt = `You are the reviewer of the code review {{ .ReviewID }} in Codexel. Review the changes below and comment on them by the add_review_comment tool of the codexel MCP server. Don't change the files and the commits. Don't start the next round, because the agent which created the changes starts it after addressing the comments. Your comments are the comments whose author is {{ .Author }}. Don't reply to or resolve the comments of the user.

After reviewing all the changes of the round, read the unresolved comments by the list_review_comments tool and do one of the following. Set round of the tools to the round which you reviewed. The round to review now is {{ .Round }}.

- If any of your comments is unresolved, call the request_review_changes tool. It passes the unresolved comments to the agent which created the changes. Then wait for the next round.
- If the review has no unresolved comments, approve the review by the approve_review tool. After the approval, you have nothing more to do.
- If only the comments of the user are unresolved, call neither of them because the user finishes the round. Wait for the next round.

If the tool failed, wait for the next round too. Wait by the following command. It exits when a later round is open, or the review is approved or discarded, and prints the state and the commits of the latest round as JSON. It may take hours, so run it in the background if you can. If it is stopped before that, run it again with the same arguments. Pass --addr if Codexel doesn't listen on the default address.

    codexel wait-review --round {{ .Round }} {{ .ReviewID }}

If state is REVIEW_STATE_OPEN, a later round is open. Read the comments and the replies by the list_review_comments tool with include_resolved, and review the difference between the commits which you reviewed last and the new commits, because multiple rounds may have been started since then. Resolve your unresolved comments by the resolve_review_comment tool if the problem is fixed or the reply shows that no change is needed. If the problem remains, leave the comment unresolved and reply with the reason by the reply_review_comment tool. Comment only on the new problems and the resolved comments whose problems remain, because the unresolved comments are passed to the agent again. Then finish the round in the same way with the round set to round of the JSON. If state is REVIEW_STATE_APPROVED or REVIEW_STATE_DISCARDED, the review ended and you have nothing more to do.

The changes in the repository {{ .Repository }} (change ID: commit ID):
{{ range .Changes }}- {{ .ChangeID }}: {{ .CommitID }}
{{ end }}
Review them by the following instructions.

{{ .Instructions }}`
)

var reviewerPromptTemplate = template.Must(template.New("reviewer").Parse(reviewerPrompt))

type ReviewHandler struct {
	config    *config.File
	store     *review.Store
	runtimes  *agentRuntimes
	approvals *review.Approvals
	now       func() time.Time

	watchersMu sync.Mutex
	watchers   map[chan *api.Review]struct{}
}

var _ api.ReviewServiceHandler = (*ReviewHandler)(nil)

func NewReviewHandler(conf *config.File, store *review.Store, herdrClient *herdr.Client, coreClient *herdrcore.Client) *ReviewHandler {
	return &ReviewHandler{
		config:    conf,
		store:     store,
		runtimes:  &agentRuntimes{herdr: herdrClient, core: coreClient},
		approvals: review.NewApprovals(),
		now:       time.Now,
		watchers:  make(map[chan *api.Review]struct{}),
	}
}

type authorKey struct{}

// withAuthor returns the context whose operations are done by the author. The default author is the user.
func withAuthor(ctx context.Context, author string) context.Context {
	return context.WithValue(ctx, authorKey{}, author)
}

func authorFrom(ctx context.Context) string {
	if v, ok := ctx.Value(authorKey{}).(string); ok {
		return v
	}
	return review.AuthorUser
}

func (h *ReviewHandler) List(ctx context.Context, req *connect.Request[api.RequestListReviews]) (*connect.Response[api.ResponseListReviews], error) {
	size := int(req.Msg.GetPageSize())
	if size < 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("page_size must not be negative"))
	}
	page := reviewPageToken{Path: req.Msg.GetPath()}
	if req.Msg.GetPageToken() != "" {
		var p reviewPageToken
		b, err := base64.RawURLEncoding.DecodeString(req.Msg.GetPageToken())
		if err == nil {
			err = json.Unmarshal(b, &p)
		}
		if err != nil || p.Path != page.Path || p.Offset < 0 {
			return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("invalid page_token"))
		}
		page = p
	}

	reviews, total, err := h.store.ListPage(ctx, page.Path, page.Offset, size)
	if err != nil {
		return nil, toReviewError(err)
	}
	res := api.ResponseListReviews_builder{Reviews: make([]*api.Review, 0, len(reviews)), TotalSize: new(int32(total))}
	for _, v := range reviews {
		res.Reviews = append(res.Reviews, toReview(v))
	}
	if next := page.Offset + len(reviews); len(reviews) > 0 && next < total {
		b, err := json.Marshal(reviewPageToken{Path: page.Path, Offset: next})
		if err != nil {
			return nil, connect.NewError(connect.CodeInternal, xerrors.WithStack(err))
		}
		res.NextPageToken = new(base64.RawURLEncoding.EncodeToString(b))
	}
	return connect.NewResponse(res.Build()), nil
}

func (h *ReviewHandler) ListApprovedCommits(ctx context.Context, req *connect.Request[api.RequestListApprovedCommits]) (*connect.Response[api.ResponseListApprovedCommits], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	commits, err := h.approvedCommits(ctx, repo)
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseListApprovedCommits_builder{CommitIds: commits}.Build()), nil
}

func (h *ReviewHandler) ListUnreviewedCommits(ctx context.Context, req *connect.Request[api.RequestListUnreviewedCommits]) (*connect.Response[api.ResponseListUnreviewedCommits], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	name, target, err := defaultBranch(ctx, repo)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	if name == "" {
		return connect.NewResponse(&api.ResponseListUnreviewedCommits{}), nil
	}
	res := api.ResponseListUnreviewedCommits_builder{DefaultBranch: new(name)}
	if !slices.Contains(req.Msg.GetBookmarks(), name) || target == "" {
		return connect.NewResponse(res.Build()), nil
	}
	rows, err := repo.Log(ctx, "trunk().."+target, 0)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	approved, err := h.approvedCommits(ctx, repo)
	if err != nil {
		return nil, err
	}
	for _, row := range rows {
		if row.Commit.CreatedByAgent() && !slices.Contains(approved, row.Commit.CommitID) {
			res.Commits = append(res.Commits, toCommit(row.Commit))
		}
	}
	return connect.NewResponse(res.Build()), nil
}

func (h *ReviewHandler) Merge(ctx context.Context, req *connect.Request[api.RequestMerge]) (*connect.Response[api.ResponseMerge], error) {
	if req.Msg.GetChangeId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("change_id is required"))
	}
	conf, err := h.config.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	i := slices.IndexFunc(conf.Repositories, func(r *config.Repository) bool { return r.Path == req.Msg.GetPath() })
	if i == -1 {
		return nil, connect.NewError(connect.CodeNotFound, xerrors.Newf("%s is not opened", req.Msg.GetPath()))
	}
	if !conf.Repositories[i].LocalMerge {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the repository doesn't merge the changes locally"))
	}
	repo := jujutsu.NewRepository(req.Msg.GetPath())
	rev := "change_id(" + req.Msg.GetChangeId() + ")"
	commit, err := repo.Show(ctx, rev)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	name, target, err := defaultBranch(ctx, repo)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	if target == "" {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the local bookmark of the default branch is not found"))
	}
	// The ancestors which are not in the default branch are merged together so that the history becomes a single line.
	merging := target + ".." + commit.CommitID
	rows, err := repo.Log(ctx, merging, 0)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	if len(rows) == 0 {
		return nil, connect.NewError(connect.CodeFailedPrecondition, xerrors.Newf("the change is already in %s", name))
	}
	// The template keyword working_copies is empty if the repository has only one workspace.
	workingCopy, err := repo.Log(ctx, "("+merging+") & working_copies()", 1)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	if len(workingCopy) > 0 {
		return nil, connect.NewError(connect.CodeFailedPrecondition, errors.New("the working copy can't be merged"))
	}
	approved, err := h.approvedCommits(ctx, repo)
	if err != nil {
		return nil, err
	}
	for _, row := range rows {
		if !slices.Contains(approved, row.Commit.CommitID) {
			return nil, connect.NewError(connect.CodeFailedPrecondition, xerrors.Newf("the change %s is not approved", row.Commit.ChangePrefix))
		}
	}

	// The descendants are moved together so that the following changes stay on the merged change.
	out, err := repo.Rebase(ctx, []string{"roots(" + merging + ")"}, jujutsu.RebaseSourceDescendants, []string{target}, jujutsu.RebaseOnto)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	rebased, err := repo.Show(ctx, rev)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	moved, err := repo.BookmarkSet(ctx, name, rebased.CommitID)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	return connect.NewResponse(api.ResponseMerge_builder{Output: new(out + "\n" + moved)}.Build()), nil
}

// approvedCommits returns the commit IDs approved in the reviews of the repository.
func (h *ReviewHandler) approvedCommits(ctx context.Context, repo *jujutsu.Repository) ([]string, error) {
	reviews, err := h.store.List(ctx, repo.Root())
	if err != nil {
		return nil, toReviewError(err)
	}
	approved, err := h.approvals.Commits(ctx, repo, reviews)
	if err != nil {
		return nil, toReviewError(err)
	}
	return approved, nil
}

func (h *ReviewHandler) Get(ctx context.Context, req *connect.Request[api.RequestGetReview]) (*connect.Response[api.ResponseGetReview], error) {
	r, err := h.store.Get(ctx, req.Msg.GetId())
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseGetReview_builder{Review: toReview(r)}.Build()), nil
}

func (h *ReviewHandler) Start(ctx context.Context, req *connect.Request[api.RequestStartReview]) (*connect.Response[api.ResponseStartReview], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	conf, err := h.config.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	r, err := review.New(ctx, repo, req.Msg.GetChangeIds(), conf.AutoViewedPatterns, h.now())
	if err != nil {
		return nil, toReviewError(err)
	}
	if err := h.store.Create(ctx, r); err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseStartReview_builder{Review: toReview(r)}.Build()), nil
}

func (h *ReviewHandler) AddComment(ctx context.Context, req *connect.Request[api.RequestAddComment]) (*connect.Response[api.ResponseAddComment], error) {
	var c *review.Comment
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		var repo review.Repository
		if req.Msg.GetStartLine() != 0 {
			v, err := openedRepository(h.config, r.Repository)
			if err != nil {
				return err
			}
			repo = v
		}
		var err error
		c, err = r.AddComment(ctx, repo, req.Msg.GetChangeId(), req.Msg.GetPath(), toSide(req.Msg.GetSide()), int(req.Msg.GetStartLine()),
			int(req.Msg.GetEndLine()), req.Msg.GetBody(), authorFrom(ctx), h.now())
		return err
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseAddComment_builder{Comment: toReviewComment(c)}.Build()), nil
}

func (h *ReviewHandler) EditComment(ctx context.Context, req *connect.Request[api.RequestEditComment]) (*connect.Response[api.ResponseEditComment], error) {
	var c *review.Comment
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		var err error
		c, err = r.EditComment(req.Msg.GetCommentId(), req.Msg.GetBody(), h.now())
		return err
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseEditComment_builder{Comment: toReviewComment(c)}.Build()), nil
}

func (h *ReviewHandler) DeleteComment(ctx context.Context, req *connect.Request[api.RequestDeleteComment]) (*connect.Response[api.ResponseDeleteComment], error) {
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		return r.DeleteComment(req.Msg.GetCommentId(), h.now())
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(&api.ResponseDeleteComment{}), nil
}

func (h *ReviewHandler) Reply(ctx context.Context, req *connect.Request[api.RequestReply]) (*connect.Response[api.ResponseReply], error) {
	var c *review.Comment
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		var err error
		c, err = r.Reply(req.Msg.GetCommentId(), req.Msg.GetBody(), authorFrom(ctx), h.now())
		return err
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseReply_builder{Comment: toReviewComment(c)}.Build()), nil
}

func (h *ReviewHandler) EditReply(ctx context.Context, req *connect.Request[api.RequestEditReply]) (*connect.Response[api.ResponseEditReply], error) {
	var c *review.Comment
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		var err error
		c, err = r.EditReply(req.Msg.GetCommentId(), req.Msg.GetReplyId(), req.Msg.GetBody(), h.now())
		return err
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseEditReply_builder{Comment: toReviewComment(c)}.Build()), nil
}

func (h *ReviewHandler) ResolveComment(ctx context.Context, req *connect.Request[api.RequestResolveComment]) (*connect.Response[api.ResponseResolveComment], error) {
	var c *review.Comment
	_, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		var err error
		c, err = r.Resolve(req.Msg.GetCommentId(), req.Msg.GetResolved(), h.now())
		return err
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseResolveComment_builder{Comment: toReviewComment(c)}.Build()), nil
}

// Finish tells the agents before finishing the review so that the user can retry if herdr or herdr-core fails. If the
// review is approved because all comments are resolved, only the running agents are told so that they can continue the
// work after the review.
func (h *ReviewHandler) Finish(ctx context.Context, req *connect.Request[api.RequestFinish]) (*connect.Response[api.ResponseFinish], error) {
	return h.finish(ctx, req.Msg.GetReviewId(), func(*review.Review) error { return nil })
}

// reviewedRequest is the request of the agent which reviewed the round.
type reviewedRequest struct {
	reviewID string
	round    int
}

// approve finishes the review only if it becomes approved.
func (h *ReviewHandler) approve(ctx context.Context, req *connect.Request[reviewedRequest]) (*connect.Response[api.ResponseFinish], error) {
	return h.finish(ctx, req.Msg.reviewID, func(r *review.Review) error {
		if err := checkReviewedRound(r, req.Msg.round); err != nil {
			return err
		}
		if r.Unresolved() {
			return xerrors.WithMessage(review.ErrInvalidState, "the review has the unresolved comments")
		}
		return nil
	})
}

// requestChanges finishes the review only if the unresolved comments are passed to the agents which created the changes.
func (h *ReviewHandler) requestChanges(ctx context.Context, req *connect.Request[reviewedRequest]) (*connect.Response[api.ResponseFinish], error) {
	return h.finish(ctx, req.Msg.reviewID, func(r *review.Review) error {
		if err := checkReviewedRound(r, req.Msg.round); err != nil {
			return err
		}
		if !r.Unresolved() {
			return xerrors.WithMessage(review.ErrInvalidState, "the review has no unresolved comments")
		}
		return nil
	})
}

// checkReviewedRound returns the error if round, which the agent reviewed, is not the latest, so that the round started
// after that is not finished without the review.
func checkReviewedRound(r *review.Review, round int) error {
	if latest := r.LatestRound(); round != latest {
		return xerrors.WithMessagef(review.ErrInvalidState, "the latest round is %d, not %d", latest, round)
	}
	return nil
}

// finish finishes the review if check returns no error. check is called again when the review is updated because the
// review may be changed while the agents are told.
func (h *ReviewHandler) finish(ctx context.Context, reviewID string, check func(*review.Review) error) (*connect.Response[api.ResponseFinish], error) {
	r, err := h.store.Get(ctx, reviewID)
	if err != nil {
		return nil, toReviewError(err)
	}
	if r.State != review.StateOpen {
		return nil, toReviewError(xerrors.WithMessagef(review.ErrInvalidState, "the review is %s", r.State))
	}
	if err := check(r); err != nil {
		return nil, toReviewError(err)
	}
	repo, err := openedRepository(h.config, r.Repository)
	if err != nil {
		return nil, err
	}
	agents, err := h.notifyAgents(ctx, repo, r, r.Unresolved())
	if err != nil {
		return nil, err
	}
	r, err = h.store.Update(ctx, r.ID, func(r *review.Review) error {
		if err := check(r); err != nil {
			return err
		}
		return r.Finish(h.now())
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	res := toReview(r)
	h.notifyWatchers(res)
	return connect.NewResponse(api.ResponseFinish_builder{Review: res, NotifiedAgents: agents}.Build()), nil
}

// notifyAgents prompts the agents which created the changes of the latest round. The agents are found by the Agent and
// Agent-Session trailers. If unresolved is true, the session of the agent which is not running is resumed in the new
// workspace of herdr or herdr-core whose working directory is the repository of the review. Otherwise the agents are
// told that the review is approved and the agents which are not running are skipped.
func (h *ReviewHandler) notifyAgents(ctx context.Context, repo *jujutsu.Repository, r *review.Review, unresolved bool) ([]*api.Agent, error) {
	commits := make([]string, 0, len(r.Changes))
	for _, v := range r.Changes {
		if commit, ok := r.Commit(r.LatestRound(), v); ok {
			commits = append(commits, commit)
		}
	}
	if len(commits) == 0 {
		return nil, nil
	}
	rows, err := repo.Log(ctx, strings.Join(commits, "|"), 0)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	var sessions [][2]string
	for _, row := range rows {
		i := slices.IndexFunc(row.Commit.Trailers, func(t jujutsu.Trailer) bool { return t.Key == jujutsu.TrailerAgent })
		j := slices.IndexFunc(row.Commit.Trailers, func(t jujutsu.Trailer) bool { return t.Key == jujutsu.TrailerAgentSession })
		if i == -1 || j == -1 {
			continue
		}
		if s := [2]string{row.Commit.Trailers[i].Value, row.Commit.Trailers[j].Value}; !slices.Contains(sessions, s) {
			sessions = append(sessions, s)
		}
	}
	if len(sessions) == 0 {
		return nil, nil
	}
	rt := h.runtimes.get(ctx)
	agents, err := rt.ListAgents(ctx)
	if err != nil {
		return nil, toConnectError(err)
	}

	prompt := approvedPrompt(r.ID)
	if unresolved {
		prompt = finishedPrompt(r.ID)
	}
	var notified []*api.Agent
	for _, s := range sessions {
		kind, sessionID := s[0], s[1]
		if k := slices.IndexFunc(agents, func(v *api.Agent) bool { return v.GetKind() == kind && v.GetSessionId() == sessionID }); k != -1 {
			if err := rt.Prompt(ctx, agents[k].GetPaneId(), prompt); err != nil {
				return nil, toConnectError(err)
			}
			notified = append(notified, agents[k])
			continue
		}
		if !unresolved {
			continue
		}

		resume, ok := resumeArgs[kind]
		if !ok {
			return nil, connect.NewError(connect.CodeFailedPrecondition, xerrors.Newf("the session %s of %s can't be resumed", sessionID, kind))
		}
		agent, err := rt.Start(ctx, "", r.Repository, agentName(kind), kind, resume(sessionID), prompt)
		if err != nil {
			return nil, toConnectError(err)
		}
		notified = append(notified, agent)
	}
	return notified, nil
}

// finishedPrompt is the prompt to the agent when the review is finished.
func finishedPrompt(id string) string {
	return "The code review " + id + " in Codexel is finished. Read the unresolved comments by the list_review_comments tool of the codexel MCP server. " +
		"Address each comment, and reply to it or resolve it. Then call the start_next_round tool."
}

// approvedPrompt is the prompt to the agent when the review is approved.
func approvedPrompt(id string) string {
	return "The code review " + id + " in Codexel is approved. Continue the work which is instructed to do after the review if any."
}

func (h *ReviewHandler) Discard(ctx context.Context, req *connect.Request[api.RequestDiscard]) (*connect.Response[api.ResponseDiscard], error) {
	r, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error { return r.Discard(h.now()) })
	if err != nil {
		return nil, toReviewError(err)
	}
	res := toReview(r)
	h.notifyWatchers(res)
	return connect.NewResponse(api.ResponseDiscard_builder{Review: res}.Build()), nil
}

func (h *ReviewHandler) StartNextRound(ctx context.Context, req *connect.Request[api.RequestStartNextRound]) (*connect.Response[api.ResponseStartNextRound], error) {
	conf, err := h.config.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	r, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		repo, err := openedRepository(h.config, r.Repository)
		if err != nil {
			return err
		}
		return r.NextRound(ctx, repo, conf.AutoViewedPatterns, h.now())
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	res := toReview(r)
	h.notifyWatchers(res)
	return connect.NewResponse(api.ResponseStartNextRound_builder{Review: res}.Build()), nil
}

// notifyWatchers sends the review to the clients of Watch.
func (h *ReviewHandler) notifyWatchers(r *api.Review) {
	h.watchersMu.Lock()
	defer h.watchersMu.Unlock()
	for ch := range h.watchers {
		select {
		case ch <- r:
		default:
		}
	}
}

// Watch sends the headers after subscribing so that the client can know when it starts to receive the reviews.
func (h *ReviewHandler) Watch(ctx context.Context, _ *connect.Request[api.RequestWatchReviews], stream *connect.ServerStream[api.ResponseWatchReviews]) error {
	ch := make(chan *api.Review, watchBufferSize)
	h.watchersMu.Lock()
	h.watchers[ch] = struct{}{}
	h.watchersMu.Unlock()
	defer func() {
		h.watchersMu.Lock()
		delete(h.watchers, ch)
		h.watchersMu.Unlock()
	}()
	if err := stream.Send(nil); err != nil {
		return xerrors.WithStack(err)
	}

	for {
		select {
		case r := <-ch:
			if err := stream.Send(api.ResponseWatchReviews_builder{Review: r}.Build()); err != nil {
				return xerrors.WithStack(err)
			}
		case <-ctx.Done():
			return nil
		}
	}
}

// reviewAgent returns the working directory and the prompt of the agent which reviews the open review and comments on
// it by MCP. The prompt is read from trunk() so that the changes under review don't change it.
func reviewAgent(ctx context.Context, conf *config.File, store *review.Store, reviewID string) (string, string, error) {
	r, err := store.Get(ctx, reviewID)
	if err != nil {
		return "", "", toReviewError(err)
	}
	if r.State != review.StateOpen {
		return "", "", toReviewError(xerrors.WithMessagef(review.ErrInvalidState, "the review is %s", r.State))
	}
	repo, err := openedRepository(conf, r.Repository)
	if err != nil {
		return "", "", err
	}
	instructions, err := repo.File(ctx, reviewPromptRevision, reviewPromptPath)
	if jjErr, ok := errors.AsType[*jujutsu.Error](err); ok {
		return "", "", connect.NewError(connect.CodeFailedPrecondition, xerrors.Newf("failed to read %s at %s: %s", reviewPromptPath, reviewPromptRevision, jjErr.Error()))
	} else if err != nil {
		return "", "", connect.NewError(connect.CodeInternal, err)
	}
	prompt, err := renderReviewerPrompt(r, string(instructions))
	if err != nil {
		return "", "", connect.NewError(connect.CodeInternal, err)
	}
	return r.Repository, prompt, nil
}

// renderReviewerPrompt returns the prompt to the agent which reviews the changes of the latest round. instructions are the
// instructions of the repository.
func renderReviewerPrompt(r *review.Review, instructions string) (string, error) {
	type change struct {
		ChangeID string
		CommitID string
	}
	var changes []change
	for _, v := range r.Changes {
		if commit, ok := r.Commit(r.LatestRound(), v); ok {
			changes = append(changes, change{ChangeID: v, CommitID: commit})
		}
	}
	var b strings.Builder
	err := reviewerPromptTemplate.Execute(&b, struct {
		ReviewID     string
		Repository   string
		Author       string
		Round        int
		Changes      []change
		Instructions string
	}{ReviewID: r.ID, Repository: r.Repository, Author: review.AuthorAgent, Round: r.LatestRound(), Changes: changes, Instructions: instructions})
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	return b.String(), nil
}

func (h *ReviewHandler) SetViewed(ctx context.Context, req *connect.Request[api.RequestSetViewed]) (*connect.Response[api.ResponseSetViewed], error) {
	r, err := h.store.Update(ctx, req.Msg.GetReviewId(), func(r *review.Review) error {
		return r.SetViewed(req.Msg.GetChangeId(), req.Msg.GetPath(), req.Msg.GetViewed(), h.now())
	})
	if err != nil {
		return nil, toReviewError(err)
	}
	return connect.NewResponse(api.ResponseSetViewed_builder{Review: toReview(r)}.Build()), nil
}

func (h *ReviewHandler) RoundDiff(ctx context.Context, req *connect.Request[api.RequestRoundDiff]) (*connect.Response[api.ResponseRoundDiff], error) {
	r, err := h.store.Get(ctx, req.Msg.GetReviewId())
	if err != nil {
		return nil, toReviewError(err)
	}
	to := int(req.Msg.GetToRound())
	if to == 0 {
		to = r.LatestRound()
	}
	from := int(req.Msg.GetFromRound())
	if from < 0 || from >= to {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("from_round must be less than to_round"))
	}
	commit, ok := r.Commit(to, req.Msg.GetChangeId())
	if !ok {
		return nil, connect.NewError(connect.CodeNotFound, errors.New("the change is not found in the round"))
	}
	repo, err := openedRepository(h.config, r.Repository)
	if err != nil {
		return nil, err
	}
	c, err := repo.Show(ctx, commit)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	var files []*jujutsu.FileDiff
	fromDescription := c.FullDescription
	if from == 0 {
		files, err = repo.Diff(ctx, commit)
	} else {
		fromCommit, ok := r.Commit(from, req.Msg.GetChangeId())
		if !ok {
			return nil, connect.NewError(connect.CodeNotFound, errors.New("the change is not found in from_round"))
		}
		files, err = repo.DiffRange(ctx, fromCommit, commit)
		if err == nil {
			var fc *jujutsu.Commit
			fc, err = repo.Show(ctx, fromCommit)
			if err == nil {
				fromDescription = fc.FullDescription
			}
		}
	}
	if err != nil {
		return nil, toJujutsuError(err)
	}
	generated, err := generatedFiles(ctx, repo, commit, files)
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRoundDiff_builder{
		Commit:    toCommit(c),
		Files:     toFileDiffs(files),
		Generated: generated,
		Message:   toFileDiff(review.MessageDiff(fromDescription, c.FullDescription)),
	}.Build()), nil
}

// reviewPageToken is the content of page_token of List. path is kept to reject the token which is used with the other request.
type reviewPageToken struct {
	Path   string `json:"path"`
	Offset int    `json:"offset"`
}

// generatedFiles returns the paths of the generated files like GitHub. linguist-generated of .gitattributes at the root
// of the commit is used if it is specified, otherwise the heuristics of Linguist are used. The content of the Go files
// is judged by the convention of Go instead of Linguist. Only the top-level .gitattributes is read. The deleted files and the binary files are judged only by the path.
// The files are read concurrently because reading each file runs jj.
func generatedFiles(ctx context.Context, repo *jujutsu.Repository, commit string, files []*jujutsu.FileDiff) ([]string, error) {
	content, err := repo.File(ctx, commit, ".gitattributes")
	if _, ok := errors.AsType[*jujutsu.Error](err); ok {
		content = nil
	} else if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	attrs := git.ParseAttributes(content)
	isGenerated := make([]bool, len(files))
	eg, ctx := errgroup.WithContext(ctx)
	eg.SetLimit(runtime.NumCPU())
	for i, v := range files {
		if g, ok := attrs.Generated(v.Path); ok {
			isGenerated[i] = g
			continue
		}
		eg.Go(func() error {
			var data []byte
			if v.Status != jujutsu.FileStatusDeleted && !v.Binary {
				d, err := repo.File(ctx, commit, v.Path)
				if err != nil {
					return toJujutsuError(err)
				}
				data = d
			}
			if path.Ext(v.Path) == ".go" {
				isGenerated[i] = enry.IsGenerated(v.Path, nil) || generatedGoRegexp.Match(data)
			} else {
				isGenerated[i] = enry.IsGenerated(v.Path, data)
			}
			return nil
		})
	}
	if err := eg.Wait(); err != nil {
		return nil, err
	}
	var generated []string
	for i, v := range files {
		if isGenerated[i] {
			generated = append(generated, v.Path)
		}
	}
	return generated, nil
}

// defaultBranch returns the name of the remote bookmark of trunk() and the commit ID of the local bookmark of the same
// name. The name is empty if trunk() has no remote bookmarks, and the commit ID is empty if the local bookmark doesn't
// exist.
func defaultBranch(ctx context.Context, repo *jujutsu.Repository) (string, string, error) {
	trunk, err := repo.Log(ctx, "trunk()", 1)
	if err != nil {
		return "", "", err
	}
	if len(trunk) == 0 || len(trunk[0].Commit.RemoteBookmarks) == 0 {
		return "", "", nil
	}
	name := trunk[0].Commit.RemoteBookmarks[0].Name
	bookmarks, err := repo.Bookmarks(ctx)
	if err != nil {
		return "", "", err
	}
	i := slices.IndexFunc(bookmarks, func(b *jujutsu.Bookmark) bool { return b.Remote == "" && b.Name == name })
	if i == -1 {
		return name, "", nil
	}
	return name, bookmarks[i].Target, nil
}

// toReviewError converts the error of the review. The errors of Connect and jj are returned as they are.
func toReviewError(err error) error {
	if _, ok := errors.AsType[*connect.Error](err); ok {
		return err
	}
	switch {
	case errors.Is(err, review.ErrNotFound):
		return connect.NewError(connect.CodeNotFound, err)
	case errors.Is(err, review.ErrInvalidArgument):
		return connect.NewError(connect.CodeInvalidArgument, err)
	case errors.Is(err, review.ErrInvalidState):
		return connect.NewError(connect.CodeFailedPrecondition, err)
	}
	return toJujutsuError(err)
}

var reviewStates = map[review.State]api.ReviewState{
	review.StateOpen:      api.ReviewState_REVIEW_STATE_OPEN,
	review.StateFinished:  api.ReviewState_REVIEW_STATE_FINISHED,
	review.StateApproved:  api.ReviewState_REVIEW_STATE_APPROVED,
	review.StateDiscarded: api.ReviewState_REVIEW_STATE_DISCARDED,
}

// resumeArgs returns the arguments of the agent to resume the session for each kind of the agents which add the
// trailers by jj-trailer.
var resumeArgs = map[string]func(sessionID string) []string{
	"claude":   func(sessionID string) []string { return []string{"--resume", sessionID} },
	"opencode": func(sessionID string) []string { return []string{"--session", sessionID} },
}

// generatedGoRegexp is the header of the generated Go files defined at https://go.dev/s/generatedcode
var generatedGoRegexp = regexp.MustCompile(`(?m)^// Code generated .* DO NOT EDIT\.$`)

var diffSides = map[review.Side]api.DiffSide{
	review.SideNew: api.DiffSide_DIFF_SIDE_NEW,
	review.SideOld: api.DiffSide_DIFF_SIDE_OLD,
}

func toSide(s api.DiffSide) review.Side {
	for k, v := range diffSides {
		if v == s {
			return k
		}
	}
	return ""
}

func toReview(r *review.Review) *api.Review {
	rounds := make([]*api.ReviewRound, 0, len(r.Rounds))
	for i, v := range r.Rounds {
		commits := make([]*api.RoundCommit, 0, len(v.Commits))
		for _, change := range r.Changes {
			if commit, ok := v.Commits[change]; ok {
				commits = append(commits, api.RoundCommit_builder{ChangeId: new(change), CommitId: new(commit)}.Build())
			}
		}
		rounds = append(rounds, api.ReviewRound_builder{Number: new(int32(i + 1)), Commits: commits, CreatedAt: new(v.CreatedAt.Unix())}.Build())
	}
	comments := make([]*api.ReviewComment, 0, len(r.Comments))
	for _, v := range r.Comments {
		comments = append(comments, toReviewComment(v))
	}
	viewed := make([]*api.ViewedFile, 0, len(r.Viewed))
	for _, v := range r.Viewed {
		viewed = append(viewed, api.ViewedFile_builder{ChangeId: new(v.ChangeID), Path: new(v.Path), Viewed: new(v.Viewed)}.Build())
	}
	return api.Review_builder{
		Id:         new(r.ID),
		Repository: new(r.Repository),
		ChangeIds:  r.Changes,
		State:      new(reviewStates[r.State]),
		Rounds:     rounds,
		Comments:   comments,
		Viewed:     viewed,
		CreatedAt:  new(r.CreatedAt.Unix()),
		UpdatedAt:  new(r.UpdatedAt.Unix()),
	}.Build()
}

func toReviewComment(c *review.Comment) *api.ReviewComment {
	replies := make([]*api.ReviewReply, 0, len(c.Replies))
	for _, v := range c.Replies {
		replies = append(replies, api.ReviewReply_builder{Id: new(v.ID), Body: new(v.Body), Author: new(v.Author), CreatedAt: new(v.CreatedAt.Unix())}.Build())
	}
	return api.ReviewComment_builder{
		Id:        new(c.ID),
		ChangeId:  new(c.ChangeID),
		Path:      new(c.Path),
		Side:      new(diffSides[c.Side]),
		StartLine: new(int32(c.StartLine)),
		EndLine:   new(int32(c.EndLine)),
		Anchor:    new(c.Anchor),
		Drifted:   new(c.Drifted),
		Round:     new(int32(c.Round)),
		Body:      new(c.Body),
		Author:    new(c.Author),
		Resolved:  new(c.Resolved),
		Replies:   replies,
		CreatedAt: new(c.CreatedAt.Unix()),
		UpdatedAt: new(c.UpdatedAt.Unix()),
	}.Build()
}

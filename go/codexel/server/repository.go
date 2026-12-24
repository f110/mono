package server

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf16"

	"connectrpc.com/connect"
	"github.com/fsnotify/fsnotify"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/jujutsu"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/lsp"
)

const (
	// snapshotInterval is the interval to snapshot the working copy while the repository is watched. The changes of the
	// files are found by the snapshot.
	snapshotInterval = 5 * time.Second
	// maxSearchMatches is the maximum number of the lines returned by SearchFiles. The lines are shown in the list of
	// the browser, so too many lines are not useful.
	maxSearchMatches = 1000
)

type RepositoryHandler struct {
	config *config.File

	mu sync.Mutex
	// languageServers is gopls of the repositories. gopls is started by the first request of the repository and
	// stopped when the repository is closed.
	languageServers map[string]*languageServer
}

var _ api.RepositoryServiceHandler = (*RepositoryHandler)(nil)

func NewRepositoryHandler(conf *config.File) *RepositoryHandler {
	return &RepositoryHandler{config: conf, languageServers: make(map[string]*languageServer)}
}

func (h *RepositoryHandler) List(ctx context.Context, _ *connect.Request[api.RequestListRepositories]) (*connect.Response[api.ResponseListRepositories], error) {
	conf, err := h.config.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	repos := make([]*api.Repository, 0, len(conf.Repositories))
	for _, v := range conf.Repositories {
		r := toRepository(v.Path)
		r.SetLocalMerge(v.LocalMerge)
		repo := jujutsu.NewRepository(v.Path)
		trunk, err := repo.Log(ctx, "trunk()", 1)
		if err == nil && len(trunk) == 1 && len(trunk[0].Commit.RemoteBookmarks) > 0 {
			var rows []*jujutsu.LogRow
			rows, err = repo.Log(ctx, "trunk()..@ ~ empty()", 1)
			r.SetUnpushed(len(rows) > 0)
		}
		if err != nil {
			logger.Log.Info("Failed to find the unpushed commits", slog.String("path", v.Path), logger.E(err))
		}
		repos = append(repos, r)
	}
	return connect.NewResponse(api.ResponseListRepositories_builder{Repositories: repos}.Build()), nil
}

func (h *RepositoryHandler) Open(ctx context.Context, req *connect.Request[api.RequestOpenRepository]) (*connect.Response[api.ResponseOpenRepository], error) {
	if req.Msg.GetPath() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("path is required"))
	}
	root, err := jujutsu.RepositoryRoot(ctx, req.Msg.GetPath())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}
	err = h.config.Update(func(c *config.Config) error {
		if !slices.ContainsFunc(c.Repositories, func(r *config.Repository) bool { return r.Path == root }) {
			c.Repositories = append(c.Repositories, &config.Repository{Path: root})
		}
		return nil
	})
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(api.ResponseOpenRepository_builder{Repository: toRepository(root)}.Build()), nil
}

func (h *RepositoryHandler) Close(_ context.Context, req *connect.Request[api.RequestCloseRepository]) (*connect.Response[api.ResponseCloseRepository], error) {
	err := h.config.Update(func(c *config.Config) error {
		c.Repositories = slices.DeleteFunc(c.Repositories, func(r *config.Repository) bool { return r.Path == req.Msg.GetPath() })
		return nil
	})
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	h.mu.Lock()
	s := h.languageServers[req.Msg.GetPath()]
	delete(h.languageServers, req.Msg.GetPath())
	h.mu.Unlock()
	if s != nil {
		_ = s.client.Close()
	}
	return connect.NewResponse(&api.ResponseCloseRepository{}), nil
}

func (h *RepositoryHandler) SetLocalMerge(_ context.Context, req *connect.Request[api.RequestSetLocalMerge]) (*connect.Response[api.ResponseSetLocalMerge], error) {
	err := h.config.Update(func(c *config.Config) error {
		i := slices.IndexFunc(c.Repositories, func(r *config.Repository) bool { return r.Path == req.Msg.GetPath() })
		if i == -1 {
			return connect.NewError(connect.CodeNotFound, xerrors.Newf("%s is not opened", req.Msg.GetPath()))
		}
		c.Repositories[i].LocalMerge = req.Msg.GetLocalMerge()
		return nil
	})
	if err != nil {
		if _, ok := errors.AsType[*connect.Error](err); ok {
			return nil, err
		}
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(&api.ResponseSetLocalMerge{}), nil
}

func (h *RepositoryHandler) Watch(ctx context.Context, req *connect.Request[api.RequestWatchRepository], stream *connect.ServerStream[api.ResponseWatchRepository]) error {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return err
	}
	dir, err := repo.OperationHeadsDir()
	if err != nil {
		return connect.NewError(connect.CodeInternal, err)
	}
	w, err := fsnotify.NewWatcher()
	if err != nil {
		return connect.NewError(connect.CodeInternal, xerrors.WithStack(err))
	}
	defer w.Close()
	if err := w.Add(dir); err != nil {
		return connect.NewError(connect.CodeInternal, xerrors.WithStack(err))
	}

	var current string
	send := func() error {
		id, err := repo.OperationID(ctx)
		if err != nil {
			return connect.NewError(connect.CodeInternal, err)
		}
		if id == current {
			return nil
		}
		current = id
		if err := stream.Send(api.ResponseWatchRepository_builder{OperationId: new(id)}.Build()); err != nil {
			return xerrors.WithStack(err)
		}
		return nil
	}
	if err := send(); err != nil {
		return err
	}

	ticker := time.NewTicker(snapshotInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := repo.Snapshot(ctx); err != nil && ctx.Err() == nil {
				logger.Log.Info("Failed to snapshot the working copy", slog.String("path", repo.Root()), logger.E(err))
			}
		case _, ok := <-w.Events:
			if !ok {
				return nil
			}
			if err := send(); err != nil {
				return err
			}
		case err, ok := <-w.Errors:
			if !ok {
				return nil
			}
			return connect.NewError(connect.CodeInternal, xerrors.WithStack(err))
		}
	}
}

func (h *RepositoryHandler) Log(ctx context.Context, req *connect.Request[api.RequestLog]) (*connect.Response[api.ResponseLog], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	rows, err := repo.Log(ctx, req.Msg.GetRevset(), int(req.Msg.GetLimit()))
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.LogRow, 0, len(rows))
	for _, v := range rows {
		lines := make([]*api.GraphLine, 0, len(v.Lines))
		for _, l := range v.Lines {
			lines = append(lines, api.GraphLine_builder{Gutter: new(l.Gutter), Content: new(l.Content), Node: new(l.Node)}.Build())
		}
		res = append(res, api.LogRow_builder{Commit: toCommit(v.Commit), Lines: lines}.Build())
	}
	return connect.NewResponse(api.ResponseLog_builder{Rows: res}.Build()), nil
}

func (h *RepositoryHandler) ListAgentCommits(ctx context.Context, req *connect.Request[api.RequestListAgentCommits]) (*connect.Response[api.ResponseListAgentCommits], error) {
	if req.Msg.GetCwd() == "" || req.Msg.GetKind() == "" || req.Msg.GetSessionId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("cwd, kind and session_id are required"))
	}
	c, err := h.config.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	var cwdRepository *api.Repository
	var paths []string
	// The agent may work in the directory which is not the repository of jj.
	if root, err := jujutsu.RepositoryRoot(ctx, req.Msg.GetCwd()); err == nil && isOpened(c, root) {
		cwdRepository = toRepository(root)
		paths = append(paths, root)
	}
	for _, v := range c.Repositories {
		if !slices.Contains(paths, v.Path) {
			paths = append(paths, v.Path)
		}
	}

	// The workspaces of the same repository find the same commits.
	found := make(map[string]struct{})
	var repos []*api.AgentCommitsOfRepository
	for _, path := range paths {
		commits, err := jujutsu.NewRepository(path).AgentCommits(ctx, req.Msg.GetKind(), req.Msg.GetSessionId())
		if err != nil {
			return nil, toJujutsuError(err)
		}
		var res []*api.Commit
		for _, v := range commits {
			if _, ok := found[v.CommitID]; ok {
				continue
			}
			found[v.CommitID] = struct{}{}
			res = append(res, toCommit(v))
		}
		if len(res) > 0 {
			repos = append(repos, api.AgentCommitsOfRepository_builder{Repository: toRepository(path), Commits: res}.Build())
		}
	}
	return connect.NewResponse(api.ResponseListAgentCommits_builder{Repository: cwdRepository, Repositories: repos}.Build()), nil
}

func (h *RepositoryHandler) GetRevision(ctx context.Context, req *connect.Request[api.RequestGetRevision]) (*connect.Response[api.ResponseGetRevision], error) {
	if req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision is required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	commit, err := repo.Show(ctx, req.Msg.GetRevision())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	files, err := repo.Diff(ctx, req.Msg.GetRevision())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	var conflicts []jujutsu.ConflictedFile
	if commit.Conflict {
		conflicts, err = repo.ConflictedFiles(ctx, req.Msg.GetRevision())
		if err != nil {
			return nil, toJujutsuError(err)
		}
	}
	return connect.NewResponse(api.ResponseGetRevision_builder{
		Commit:      toCommit(commit),
		Description: new(commit.FullDescription),
		Files:       toFileDiffs(files),
		Conflicts:   toConflictedFiles(conflicts),
	}.Build()), nil
}

func (h *RepositoryHandler) New(ctx context.Context, req *connect.Request[api.RequestNew]) (*connect.Response[api.ResponseNew], error) {
	if len(req.Msg.GetRevisions()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revisions are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.New(ctx, req.Msg.GetRevisions()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseNew_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Edit(ctx context.Context, req *connect.Request[api.RequestEdit]) (*connect.Response[api.ResponseEdit], error) {
	if req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision is required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.Edit(ctx, req.Msg.GetRevision()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseEdit_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Abandon(ctx context.Context, req *connect.Request[api.RequestAbandon]) (*connect.Response[api.ResponseAbandon], error) {
	if len(req.Msg.GetRevisions()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revisions are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.Abandon(ctx, req.Msg.GetRevisions()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseAbandon_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Describe(ctx context.Context, req *connect.Request[api.RequestDescribe]) (*connect.Response[api.ResponseDescribe], error) {
	if req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision is required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.Describe(ctx, req.Msg.GetRevision(), req.Msg.GetDescription())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseDescribe_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Commit(ctx context.Context, req *connect.Request[api.RequestCommit]) (*connect.Response[api.ResponseCommit], error) {
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.Commit(ctx, req.Msg.GetDescription()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseCommit_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Undo(ctx context.Context, req *connect.Request[api.RequestUndo]) (*connect.Response[api.ResponseUndo], error) {
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.Undo(ctx) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseUndo_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Rebase(ctx context.Context, req *connect.Request[api.RequestRebase]) (*connect.Response[api.ResponseRebase], error) {
	source, ok := rebaseSources[req.Msg.GetSource()]
	if !ok {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("source is required"))
	}
	target, ok := rebaseTargets[req.Msg.GetTarget()]
	if !ok {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("target is required"))
	}
	if len(req.Msg.GetRevisions()) == 0 || len(req.Msg.GetDestinations()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revisions and destinations are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.Rebase(ctx, req.Msg.GetRevisions(), source, req.Msg.GetDestinations(), target)
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRebase_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Squash(ctx context.Context, req *connect.Request[api.RequestSquash]) (*connect.Response[api.ResponseSquash], error) {
	if len(req.Msg.GetRevisions()) == 0 || req.Msg.GetInto() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revisions and into are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.Squash(ctx, req.Msg.GetRevisions(), req.Msg.GetInto(), req.Msg.GetDescription())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseSquash_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Evolog(ctx context.Context, req *connect.Request[api.RequestEvolog]) (*connect.Response[api.ResponseEvolog], error) {
	if req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision is required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	entries, err := repo.Evolog(ctx, req.Msg.GetRevision())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.EvologEntry, 0, len(entries))
	for _, v := range entries {
		res = append(res, api.EvologEntry_builder{
			CommitId:     new(v.CommitID),
			Timestamp:    new(v.Timestamp),
			Operation:    new(v.Operation),
			Predecessors: v.Predecessors,
			Files:        toFileDiffs(v.Files),
		}.Build())
	}
	return connect.NewResponse(api.ResponseEvolog_builder{Entries: res}.Build()), nil
}

func (h *RepositoryHandler) Split(ctx context.Context, req *connect.Request[api.RequestSplit]) (*connect.Response[api.ResponseSplit], error) {
	if req.Msg.GetRevision() == "" || len(req.Msg.GetFiles()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision and files are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.Split(ctx, req.Msg.GetRevision(), req.Msg.GetDescription(), req.Msg.GetFiles())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseSplit_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Restore(ctx context.Context, req *connect.Request[api.RequestRestore]) (*connect.Response[api.ResponseRestore], error) {
	if req.Msg.GetRevision() == "" || len(req.Msg.GetFiles()) == 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision and files are required"))
	}
	out, err := h.mutate(req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.Restore(ctx, req.Msg.GetRevision(), req.Msg.GetFiles())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRestore_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) DiffRange(ctx context.Context, req *connect.Request[api.RequestDiffRange]) (*connect.Response[api.ResponseDiffRange], error) {
	if req.Msg.GetFrom() == "" || req.Msg.GetTo() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("from and to are required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	files, err := repo.DiffRange(ctx, req.Msg.GetFrom(), req.Msg.GetTo())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	return connect.NewResponse(api.ResponseDiffRange_builder{Files: toFileDiffs(files)}.Build()), nil
}

func (h *RepositoryHandler) ListBookmarks(ctx context.Context, req *connect.Request[api.RequestListBookmarks]) (*connect.Response[api.ResponseListBookmarks], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	bookmarks, err := repo.Bookmarks(ctx)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.Bookmark, 0, len(bookmarks))
	for _, v := range bookmarks {
		res = append(res, api.Bookmark_builder{
			Name:        new(v.Name),
			Remote:      new(v.Remote),
			Tracked:     new(v.Tracked),
			Conflict:    new(v.Conflict),
			Synced:      new(v.Synced),
			Target:      new(v.Target),
			Ahead:       new(int32(v.Ahead)),
			Behind:      new(int32(v.Behind)),
			Description: new(v.Description),
		}.Build())
	}
	return connect.NewResponse(api.ResponseListBookmarks_builder{Bookmarks: res}.Build()), nil
}

func (h *RepositoryHandler) SetBookmark(ctx context.Context, req *connect.Request[api.RequestSetBookmark]) (*connect.Response[api.ResponseSetBookmark], error) {
	if req.Msg.GetName() == "" || req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name and revision are required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.BookmarkSet(ctx, req.Msg.GetName(), req.Msg.GetRevision())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseSetBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) MoveBookmark(ctx context.Context, req *connect.Request[api.RequestMoveBookmark]) (*connect.Response[api.ResponseMoveBookmark], error) {
	if req.Msg.GetName() == "" || req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name and revision are required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.BookmarkMove(ctx, req.Msg.GetName(), req.Msg.GetRevision())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseMoveBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) DeleteBookmark(ctx context.Context, req *connect.Request[api.RequestDeleteBookmark]) (*connect.Response[api.ResponseDeleteBookmark], error) {
	if req.Msg.GetName() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name is required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.BookmarkDelete(ctx, req.Msg.GetName()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseDeleteBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) ForgetBookmark(ctx context.Context, req *connect.Request[api.RequestForgetBookmark]) (*connect.Response[api.ResponseForgetBookmark], error) {
	if req.Msg.GetName() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name is required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.BookmarkForget(ctx, req.Msg.GetName()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseForgetBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) TrackBookmark(ctx context.Context, req *connect.Request[api.RequestTrackBookmark]) (*connect.Response[api.ResponseTrackBookmark], error) {
	if req.Msg.GetName() == "" || req.Msg.GetRemote() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name and remote are required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.BookmarkTrack(ctx, req.Msg.GetName(), req.Msg.GetRemote())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseTrackBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) UntrackBookmark(ctx context.Context, req *connect.Request[api.RequestUntrackBookmark]) (*connect.Response[api.ResponseUntrackBookmark], error) {
	if req.Msg.GetName() == "" || req.Msg.GetRemote() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name and remote are required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.BookmarkUntrack(ctx, req.Msg.GetName(), req.Msg.GetRemote())
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseUntrackBookmark_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Fetch(ctx context.Context, req *connect.Request[api.RequestFetch]) (*connect.Response[api.ResponseFetch], error) {
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.GitFetch(ctx) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseFetch_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) Push(ctx context.Context, req *connect.Request[api.RequestPush]) (*connect.Response[api.ResponsePush], error) {
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.GitPush(ctx, req.Msg.GetBookmarks()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponsePush_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) ListOperations(ctx context.Context, req *connect.Request[api.RequestListOperations]) (*connect.Response[api.ResponseListOperations], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	ops, err := repo.Operations(ctx, int(req.Msg.GetLimit()))
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.Operation, 0, len(ops))
	for _, v := range ops {
		res = append(res, api.Operation_builder{
			Id:          new(v.ID),
			Description: new(v.Description),
			User:        new(v.User),
			Time:        new(v.Time),
			Current:     new(v.Current),
		}.Build())
	}
	return connect.NewResponse(api.ResponseListOperations_builder{Operations: res}.Build()), nil
}

func (h *RepositoryHandler) RevertOperation(ctx context.Context, req *connect.Request[api.RequestRevertOperation]) (*connect.Response[api.ResponseRevertOperation], error) {
	if req.Msg.GetId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("id is required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.OperationRevert(ctx, req.Msg.GetId()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRevertOperation_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) RestoreOperation(ctx context.Context, req *connect.Request[api.RequestRestoreOperation]) (*connect.Response[api.ResponseRestoreOperation], error) {
	if req.Msg.GetId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("id is required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.OperationRestore(ctx, req.Msg.GetId()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRestoreOperation_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) GetFile(ctx context.Context, req *connect.Request[api.RequestGetFile]) (*connect.Response[api.ResponseGetFile], error) {
	if req.Msg.GetRevision() == "" || req.Msg.GetFile() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision and file are required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	if filepath.IsLocal(req.Msg.GetFile()) {
		content, err := repo.File(ctx, req.Msg.GetRevision(), req.Msg.GetFile())
		if err != nil {
			return nil, toJujutsuError(err)
		}
		return connect.NewResponse(api.ResponseGetFile_builder{Content: content}.Build()), nil
	}

	root, rel, err := libraryFile(ctx, req.Msg.GetPath(), req.Msg.GetFile())
	if err != nil {
		return nil, err
	}
	r, err := os.OpenRoot(root)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	defer r.Close()
	content, err := r.ReadFile(rel)
	if errors.Is(err, os.ErrNotExist) {
		return nil, connect.NewError(connect.CodeNotFound, err)
	} else if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(api.ResponseGetFile_builder{Content: content}.Build()), nil
}

func (h *RepositoryHandler) ListFiles(ctx context.Context, req *connect.Request[api.RequestListFiles]) (*connect.Response[api.ResponseListFiles], error) {
	if req.Msg.GetRevision() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision is required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	files, err := repo.Files(ctx, req.Msg.GetRevision())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	return connect.NewResponse(api.ResponseListFiles_builder{Files: files}.Build()), nil
}

func (h *RepositoryHandler) SearchFiles(ctx context.Context, req *connect.Request[api.RequestSearchFiles]) (*connect.Response[api.ResponseSearchFiles], error) {
	if req.Msg.GetRevision() == "" || req.Msg.GetPattern() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("revision and pattern are required"))
	}
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	kind := "substring:"
	if req.Msg.GetRegex() {
		kind = "regex:"
	}
	found, err := repo.SearchFiles(ctx, req.Msg.GetRevision(), kind+req.Msg.GetPattern())
	if err != nil {
		return nil, toJujutsuError(err)
	}
	matches := make([]*api.SearchMatch, 0, min(len(found), maxSearchMatches))
	for _, v := range found[:min(len(found), maxSearchMatches)] {
		matches = append(matches, api.SearchMatch_builder{File: new(v.File), Line: new(int32(v.Line)), Text: new(v.Text)}.Build())
	}
	return connect.NewResponse(api.ResponseSearchFiles_builder{Matches: matches, Truncated: new(len(found) > maxSearchMatches)}.Build()), nil
}

func (h *RepositoryHandler) FindLocations(ctx context.Context, req *connect.Request[api.RequestFindLocations]) (*connect.Response[api.ResponseFindLocations], error) {
	if req.Msg.GetLine() < 1 || req.Msg.GetCharacter() < 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("line and character are required"))
	}
	client, file, err := h.workingCopyLanguageServer(ctx, req.Msg.GetPath(), req.Msg.GetRevision(), req.Msg.GetFile())
	if err != nil {
		return nil, err
	}

	line, character := int(req.Msg.GetLine())-1, int(req.Msg.GetCharacter())
	var locations []lsp.Location
	switch req.Msg.GetKind() {
	case api.LocationKind_LOCATION_KIND_DEFINITION:
		locations, err = client.Definition(ctx, file, line, character)
	case api.LocationKind_LOCATION_KIND_REFERENCE:
		locations, err = client.References(ctx, file, line, character)
	case api.LocationKind_LOCATION_KIND_IMPLEMENTATION:
		locations, err = client.Implementation(ctx, file, line, character)
	default:
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("kind is required"))
	}
	if resErr, ok := errors.AsType[*lsp.ResponseError](err); ok {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New(resErr.Message))
	} else if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	libraries, err := libraryRoots(ctx, req.Msg.GetPath())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	res, err := toSourceLocations(req.Msg.GetPath(), libraries, locations)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(api.ResponseFindLocations_builder{Locations: res}.Build()), nil
}

func (h *RepositoryHandler) GetSemanticTokens(ctx context.Context, req *connect.Request[api.RequestGetSemanticTokens]) (*connect.Response[api.ResponseGetSemanticTokens], error) {
	client, file, err := h.workingCopyLanguageServer(ctx, req.Msg.GetPath(), req.Msg.GetRevision(), req.Msg.GetFile())
	if err != nil {
		return nil, err
	}
	tokens, err := client.SemanticTokens(ctx, file)
	if resErr, ok := errors.AsType[*lsp.ResponseError](err); ok {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New(resErr.Message))
	} else if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	res := make([]*api.SemanticToken, 0, len(tokens))
	for _, v := range tokens {
		res = append(res, api.SemanticToken_builder{
			Line:           new(int32(v.Line + 1)),
			StartCharacter: new(int32(v.Character)),
			EndCharacter:   new(int32(v.Character + v.Length)),
			Type:           new(v.Type),
			Modifiers:      v.Modifiers,
		}.Build())
	}
	return connect.NewResponse(api.ResponseGetSemanticTokens_builder{Tokens: res}.Build()), nil
}

func (h *RepositoryHandler) GetDocumentSymbols(ctx context.Context, req *connect.Request[api.RequestGetDocumentSymbols]) (*connect.Response[api.ResponseGetDocumentSymbols], error) {
	client, file, err := h.workingCopyLanguageServer(ctx, req.Msg.GetPath(), req.Msg.GetRevision(), req.Msg.GetFile())
	if err != nil {
		return nil, err
	}
	symbols, err := client.DocumentSymbols(ctx, file)
	if resErr, ok := errors.AsType[*lsp.ResponseError](err); ok {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New(resErr.Message))
	} else if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(api.ResponseGetDocumentSymbols_builder{Symbols: toDocumentSymbols(symbols)}.Build()), nil
}

func (h *RepositoryHandler) ListWorkspaces(ctx context.Context, req *connect.Request[api.RequestListRepositoryWorkspaces]) (*connect.Response[api.ResponseListRepositoryWorkspaces], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	workspaces, err := repo.Workspaces(ctx)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.RepositoryWorkspace, 0, len(workspaces))
	for _, v := range workspaces {
		res = append(res, api.RepositoryWorkspace_builder{Name: new(v.Name), Target: new(v.Target), Root: new(v.Root)}.Build())
	}
	return connect.NewResponse(api.ResponseListRepositoryWorkspaces_builder{Workspaces: res}.Build()), nil
}

func (h *RepositoryHandler) AddWorkspace(ctx context.Context, req *connect.Request[api.RequestAddRepositoryWorkspace]) (*connect.Response[api.ResponseAddRepositoryWorkspace], error) {
	name := req.Msg.GetName()
	if name == "" || req.Msg.GetRevision() == "" || filepath.Base(name) != name || name == "." || name == ".." {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("valid name and revision are required"))
	}
	// The workspace is created next to the repository like lightjj.
	root := filepath.Join(filepath.Dir(req.Msg.GetPath()), filepath.Base(req.Msg.GetPath())+"-"+name)
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) {
		return r.WorkspaceAdd(ctx, name, req.Msg.GetRevision(), root)
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseAddRepositoryWorkspace_builder{Output: new(out), Root: new(root)}.Build()), nil
}

func (h *RepositoryHandler) ForgetWorkspace(ctx context.Context, req *connect.Request[api.RequestForgetRepositoryWorkspace]) (*connect.Response[api.ResponseForgetRepositoryWorkspace], error) {
	name := req.Msg.GetName()
	out, err := mutateClosedWorkspace(ctx, h.config, req.Msg.GetPath(), name, func(r *jujutsu.Repository, _ string) (string, error) { return r.WorkspaceForget(ctx, name) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseForgetRepositoryWorkspace_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) RemoveWorkspace(ctx context.Context, req *connect.Request[api.RequestRemoveRepositoryWorkspace]) (*connect.Response[api.ResponseRemoveRepositoryWorkspace], error) {
	name := req.Msg.GetName()
	out, err := mutateClosedWorkspace(ctx, h.config, req.Msg.GetPath(), name, func(r *jujutsu.Repository, root string) (string, error) {
		isBazel := root != "" && slices.ContainsFunc(bazelBoundaryFiles, func(v string) bool {
			info, err := os.Stat(filepath.Join(root, v))
			return err == nil && info.Mode().IsRegular()
		})
		var cleanErr error
		if isBazel {
			// The output base is found by the path of the workspace, so it has to be deleted before the directory.
			cmd := exec.CommandContext(ctx, "bazel", "clean", "--expunge")
			cmd.Dir = root
			if out, err := cmd.CombinedOutput(); err != nil {
				cleanErr = xerrors.WithMessagef(err, "failed to delete the output base of Bazel: %s", bytes.TrimSpace(out))
				logger.Log.Warn("Failed to delete the output base of Bazel", slog.String("root", root), logger.E(cleanErr))
			}
		}
		out, err := r.WorkspaceRemove(ctx, name)
		if err != nil {
			return "", err
		}
		if cleanErr != nil {
			// The workspace is removed even if the output base is left, because the output base is only the cache.
			out += "\n" + cleanErr.Error()
		}
		return out, nil
	})
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRemoveRepositoryWorkspace_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) RenameWorkspace(ctx context.Context, req *connect.Request[api.RequestRenameRepositoryWorkspace]) (*connect.Response[api.ResponseRenameRepositoryWorkspace], error) {
	if req.Msg.GetName() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("name is required"))
	}
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.WorkspaceRename(ctx, req.Msg.GetName()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRenameRepositoryWorkspace_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) UpdateStale(ctx context.Context, req *connect.Request[api.RequestUpdateStale]) (*connect.Response[api.ResponseUpdateStale], error) {
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.WorkspaceUpdateStale(ctx) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseUpdateStale_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) ListAliases(ctx context.Context, req *connect.Request[api.RequestListAliases]) (*connect.Response[api.ResponseListAliases], error) {
	repo, err := openedRepository(h.config, req.Msg.GetPath())
	if err != nil {
		return nil, err
	}
	aliases, err := repo.Aliases(ctx)
	if err != nil {
		return nil, toJujutsuError(err)
	}
	res := make([]*api.Alias, 0, len(aliases))
	for _, v := range aliases {
		res = append(res, api.Alias_builder{Name: new(v.Name), Args: v.Args}.Build())
	}
	return connect.NewResponse(api.ResponseListAliases_builder{Aliases: res}.Build()), nil
}

func (h *RepositoryHandler) RunAlias(ctx context.Context, req *connect.Request[api.RequestRunAlias]) (*connect.Response[api.ResponseRunAlias], error) {
	out, err := mutate(h.config, req.Msg.GetPath(), func(r *jujutsu.Repository) (string, error) { return r.RunAlias(ctx, req.Msg.GetName()) })
	if err != nil {
		return nil, err
	}
	return connect.NewResponse(api.ResponseRunAlias_builder{Output: new(out)}.Build()), nil
}

func (h *RepositoryHandler) mutate(path string, fn func(*jujutsu.Repository) (string, error)) (string, error) {
	return mutate(h.config, path, fn)
}

// workingCopyLanguageServer returns gopls of the repository of path and the absolute path of the Go file. file is the
// path in the repository or the absolute path in the libraries. revision must be the current working copy because gopls
// analyzes the files in the directory.
func (h *RepositoryHandler) workingCopyLanguageServer(ctx context.Context, path, revision, file string) (*lsp.Client, string, error) {
	if revision == "" || file == "" {
		return nil, "", connect.NewError(connect.CodeInvalidArgument, errors.New("revision and file are required"))
	}
	if filepath.Ext(file) != ".go" {
		return nil, "", connect.NewError(connect.CodeInvalidArgument, xerrors.Newf("only the Go files are supported: %s", file))
	}
	repo, err := openedRepository(h.config, path)
	if err != nil {
		return nil, "", err
	}
	abs := filepath.Join(path, file)
	if !filepath.IsLocal(file) {
		dir, rel, err := libraryFile(ctx, path, file)
		if err != nil {
			return nil, "", err
		}
		abs = filepath.Join(dir, rel)
	}
	rows, err := repo.Log(ctx, "@", 1)
	if err != nil {
		return nil, "", toJujutsuError(err)
	}
	if len(rows) != 1 || rows[0].Commit.CommitID != revision {
		return nil, "", connect.NewError(connect.CodeFailedPrecondition, errors.New("only the current working copy is supported"))
	}
	client, err := h.languageServer(ctx, repo, path, revision)
	if errors.Is(err, exec.ErrNotFound) {
		return nil, "", connect.NewError(connect.CodeFailedPrecondition, errors.New("gopls is not found in PATH"))
	} else if err != nil {
		return nil, "", connect.NewError(connect.CodeInternal, err)
	}
	return client, abs, nil
}

// languageServer returns gopls of the repository whose working copy is commitID. gopls is notified of the files changed
// since the previous request because it doesn't watch the files by itself. gopls is restarted if it exited or the
// changes can't be found.
func (h *RepositoryHandler) languageServer(ctx context.Context, repo *jujutsu.Repository, path, commitID string) (*lsp.Client, error) {
	h.mu.Lock()
	defer h.mu.Unlock()

	s := h.languageServers[path]
	if s != nil {
		select {
		case <-s.client.Done():
			s = nil
		default:
		}
	}
	if s != nil && s.commitID != commitID {
		diffs, err := repo.DiffRange(ctx, s.commitID, commitID)
		if err == nil {
			err = s.client.DidChangeWatchedFiles(fileEvents(path, diffs))
		}
		if err != nil {
			logger.Log.Info("Restart gopls because it can't be notified of the changes", slog.String("path", path), logger.E(err))
			_ = s.client.Close()
			s = nil
		} else {
			s.commitID = commitID
		}
	}
	if s == nil {
		c, err := lsp.Start(ctx, path, map[string]any{"semanticTokens": true}, "gopls", "-remote=auto")
		if err != nil {
			delete(h.languageServers, path)
			return nil, err
		}
		s = &languageServer{client: c, commitID: commitID}
		h.languageServers[path] = s
	}
	return s.client, nil
}

// methodName matches the name of the method returned by gopls. The groups are the name of the type of the receiver
// without the type parameters and the name of the method.
var methodName = regexp.MustCompile(`^\(\*?([^)\[]+)(?:\[[^)]*\])?\)\.(.+)$`)

// bazelBoundaryFiles is the files which mark the root of the workspace of Bazel.
var bazelBoundaryFiles = []string{"MODULE.bazel", "REPO.bazel", "WORKSPACE.bazel", "WORKSPACE"}

// symbolKindOrder is the order of the kinds of the symbols in the same level. The kinds follow the order of the
// declarations in the Go file, and the types are in the same group because all of them are declared by type.
var symbolKindOrder = map[string]int{"constant": 1, "variable": 2, "struct": 3, "interface": 3, "class": 3, "field": 4, "method": 5, "function": 6}

var rebaseSources = map[api.RebaseSource]jujutsu.RebaseSource{
	api.RebaseSource_REBASE_SOURCE_REVISIONS:   jujutsu.RebaseRevisions,
	api.RebaseSource_REBASE_SOURCE_DESCENDANTS: jujutsu.RebaseSourceDescendants,
	api.RebaseSource_REBASE_SOURCE_BRANCH:      jujutsu.RebaseBranch,
}

var rebaseTargets = map[api.RebaseTarget]jujutsu.RebaseTarget{
	api.RebaseTarget_REBASE_TARGET_ONTO:          jujutsu.RebaseOnto,
	api.RebaseTarget_REBASE_TARGET_INSERT_AFTER:  jujutsu.RebaseInsertAfter,
	api.RebaseTarget_REBASE_TARGET_INSERT_BEFORE: jujutsu.RebaseInsertBefore,
}

var fileStatuses = map[jujutsu.FileStatus]api.FileStatus{
	jujutsu.FileStatusModified: api.FileStatus_FILE_STATUS_MODIFIED,
	jujutsu.FileStatusAdded:    api.FileStatus_FILE_STATUS_ADDED,
	jujutsu.FileStatusDeleted:  api.FileStatus_FILE_STATUS_DELETED,
	jujutsu.FileStatusRenamed:  api.FileStatus_FILE_STATUS_RENAMED,
	jujutsu.FileStatusCopied:   api.FileStatus_FILE_STATUS_COPIED,
}

var diffLineKinds = map[jujutsu.DiffLineKind]api.DiffLineKind{
	jujutsu.DiffLineContext: api.DiffLineKind_DIFF_LINE_KIND_CONTEXT,
	jujutsu.DiffLineAdded:   api.DiffLineKind_DIFF_LINE_KIND_ADDED,
	jujutsu.DiffLineRemoved: api.DiffLineKind_DIFF_LINE_KIND_REMOVED,
}

// languageServer is gopls of the repository. commitID is the working copy which gopls is notified of.
type languageServer struct {
	client   *lsp.Client
	commitID string
}

// openAgentRepositories opens the repositories where the agents work. The home directory is excluded because the agent
// started there is not for the repository.
func openAgentRepositories(ctx context.Context, conf *config.File, cwds []string, repositoryRoot func(context.Context, string) (string, error)) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return xerrors.WithStack(err)
	}
	var roots []string
	for _, v := range cwds {
		if v == home {
			continue
		}
		// The agent may work in the directory which is not the repository of jj.
		root, err := repositoryRoot(ctx, v)
		if err != nil {
			continue
		}
		if !slices.Contains(roots, root) {
			roots = append(roots, root)
		}
	}
	c, err := conf.Load()
	if err != nil {
		return err
	}
	if !slices.ContainsFunc(roots, func(root string) bool { return !isOpened(c, root) }) {
		return nil
	}
	return conf.Update(func(c *config.Config) error {
		for _, v := range roots {
			if !isOpened(c, v) {
				c.Repositories = append(c.Repositories, &config.Repository{Path: v})
			}
		}
		return nil
	})
}

func isOpened(c *config.Config, path string) bool {
	return slices.ContainsFunc(c.Repositories, func(r *config.Repository) bool { return r.Path == path })
}

// mutate runs the operation on the opened repository.
func mutate(conf *config.File, path string, fn func(*jujutsu.Repository) (string, error)) (string, error) {
	repo, err := openedRepository(conf, path)
	if err != nil {
		return "", err
	}
	out, err := fn(repo)
	if err != nil {
		return "", toJujutsuError(err)
	}
	return out, nil
}

// mutateClosedWorkspace runs fn on the workspace of name in the repository of path. fn takes the root of the workspace,
// which is empty if jj doesn't know it. The workspace opened in Codexel is rejected because fn stops tracking the
// workspace.
func mutateClosedWorkspace(ctx context.Context, conf *config.File, path, name string, fn func(repo *jujutsu.Repository, root string) (string, error)) (string, error) {
	if name == "" {
		return "", connect.NewError(connect.CodeInvalidArgument, errors.New("name is required"))
	}
	repo, err := openedRepository(conf, path)
	if err != nil {
		return "", err
	}
	workspaces, err := repo.Workspaces(ctx)
	if err != nil {
		return "", toJujutsuError(err)
	}
	c, err := conf.Load()
	if err != nil {
		return "", connect.NewError(connect.CodeInternal, err)
	}
	var root string
	for _, w := range workspaces {
		if w.Name != name {
			continue
		}
		if slices.ContainsFunc(c.Repositories, func(r *config.Repository) bool { return sameDir(r.Path, w.Root) }) {
			return "", connect.NewError(connect.CodeFailedPrecondition, xerrors.Newf("%s is opened. Close it first", w.Root))
		}
		root = w.Root
	}
	out, err := fn(repo, root)
	if err != nil {
		return "", toJujutsuError(err)
	}
	return out, nil
}

func toFileDiffs(files []*jujutsu.FileDiff) []*api.FileDiff {
	res := make([]*api.FileDiff, 0, len(files))
	for _, f := range files {
		res = append(res, toFileDiff(f))
	}
	return res
}

func toConflictedFiles(files []jujutsu.ConflictedFile) []*api.ConflictedFile {
	res := make([]*api.ConflictedFile, 0, len(files))
	for _, f := range files {
		res = append(res, api.ConflictedFile_builder{Path: new(f.Path), Sides: new(int32(f.Sides))}.Build())
	}
	return res
}

func toFileDiff(f *jujutsu.FileDiff) *api.FileDiff {
	hunks := make([]*api.Hunk, 0, len(f.Hunks))
	for _, h := range f.Hunks {
		lines := make([]*api.DiffLine, 0, len(h.Lines))
		for _, l := range h.Lines {
			lines = append(lines, api.DiffLine_builder{
				Kind:      new(diffLineKinds[l.Kind]),
				Text:      new(l.Text),
				OldLine:   new(int32(l.OldLine)),
				NewLine:   new(int32(l.NewLine)),
				NoNewline: new(l.NoNewline),
			}.Build())
		}
		hunks = append(hunks, api.Hunk_builder{
			OldStart: new(int32(h.OldStart)),
			OldLines: new(int32(h.OldLines)),
			NewStart: new(int32(h.NewStart)),
			NewLines: new(int32(h.NewLines)),
			Section:  new(h.Section),
			Lines:    lines,
		}.Build())
	}
	return api.FileDiff_builder{
		Path:    new(f.Path),
		OldPath: new(f.OldPath),
		Status:  new(fileStatuses[f.Status]),
		Binary:  new(f.Binary),
		Hunks:   hunks,
		Added:   new(int32(f.Added)),
		Removed: new(int32(f.Removed)),
	}.Build()
}

// fileEvents returns the changes of the files in root for the language server.
func fileEvents(root string, diffs []*jujutsu.FileDiff) []lsp.FileEvent {
	var events []lsp.FileEvent
	for _, v := range diffs {
		path := filepath.Join(root, filepath.FromSlash(v.Path))
		switch v.Status {
		case jujutsu.FileStatusAdded, jujutsu.FileStatusCopied:
			events = append(events, lsp.FileEvent{Path: path, Type: lsp.FileCreated})
		case jujutsu.FileStatusDeleted:
			events = append(events, lsp.FileEvent{Path: path, Type: lsp.FileDeleted})
		case jujutsu.FileStatusRenamed:
			events = append(events,
				lsp.FileEvent{Path: filepath.Join(root, filepath.FromSlash(v.OldPath)), Type: lsp.FileDeleted},
				lsp.FileEvent{Path: path, Type: lsp.FileCreated},
			)
		default:
			events = append(events, lsp.FileEvent{Path: path, Type: lsp.FileChanged})
		}
	}
	return events
}

// toDocumentSymbols converts the symbols of gopls grouped by the kind and sorted by the name in each group. gopls
// returns the methods as the symbols next to the type of the receiver with the name like (*T).Name, so the methods are
// moved to the children of the type with the name of the method. The methods of the type declared in the other file
// are kept as they are.
func toDocumentSymbols(symbols []lsp.DocumentSymbol) []*api.DocumentSymbol {
	res := make([]*api.DocumentSymbol, 0, len(symbols))
	types := make(map[string]*api.DocumentSymbol)
	var methods [][]string
	for _, v := range symbols {
		s := api.DocumentSymbol_builder{
			Name:           new(v.Name),
			Kind:           new(v.Kind),
			Line:           new(int32(v.Line + 1)),
			StartCharacter: new(int32(v.StartCharacter)),
			EndCharacter:   new(int32(v.EndCharacter)),
			Children:       toDocumentSymbols(v.Children),
		}.Build()
		if m := methodName.FindStringSubmatch(v.Name); v.Kind == "method" && m != nil {
			methods = append(methods, m)
		}
		res = append(res, s)
		types[v.Name] = s
	}
	for _, m := range methods {
		t, ok := types[m[1]]
		if !ok {
			continue
		}
		method := types[m[0]]
		method.SetName(m[2])
		t.SetChildren(sortDocumentSymbols(append(t.GetChildren(), method)))
		res = slices.DeleteFunc(res, func(s *api.DocumentSymbol) bool { return s == method })
	}
	return sortDocumentSymbols(res)
}

func sortDocumentSymbols(symbols []*api.DocumentSymbol) []*api.DocumentSymbol {
	slices.SortStableFunc(symbols, func(a, b *api.DocumentSymbol) int {
		return cmp.Or(
			cmp.Compare(symbolKindOrder[a.GetKind()], symbolKindOrder[b.GetKind()]),
			strings.Compare(strings.ToLower(a.GetName()), strings.ToLower(b.GetName())),
			strings.Compare(a.GetName(), b.GetName()),
		)
	})
	return symbols
}

// toSourceLocations returns the locations in root or libraries with the content of the lines. The file of the location
// in libraries is the absolute path. The other locations are excluded because the file browser can't show them.
func toSourceLocations(root string, libraries []string, locations []lsp.Location) ([]*api.SourceLocation, error) {
	roots := withResolvedSymlinks([]string{root})
	files := make(map[string][]string)
	res := make([]*api.SourceLocation, 0, len(locations))
	for _, v := range locations {
		file := v.Path
		dir, rel, ok := relativeTo(roots, v.Path)
		if ok {
			file = rel
		} else if dir, rel, ok = relativeTo(libraries, v.Path); !ok {
			continue
		}
		lines, ok := files[v.Path]
		if !ok {
			f, err := os.OpenInRoot(dir, rel)
			if err != nil {
				return nil, xerrors.WithStack(err)
			}
			b, err := io.ReadAll(f)
			f.Close()
			if err != nil {
				return nil, xerrors.WithStack(err)
			}
			lines = strings.Split(string(b), "\n")
			files[v.Path] = lines
		}
		var text string
		if v.StartLine < len(lines) {
			text = strings.TrimSuffix(lines[v.StartLine], "\r")
		}
		end := v.EndCharacter
		if v.EndLine != v.StartLine {
			end = len(utf16.Encode([]rune(text)))
		}
		res = append(res, api.SourceLocation_builder{
			File:           new(filepath.ToSlash(file)),
			Line:           new(int32(v.StartLine + 1)),
			StartCharacter: new(int32(v.StartCharacter)),
			EndCharacter:   new(int32(end)),
			Text:           new(text),
		}.Build())
	}
	return res, nil
}

// libraryRoots returns GOROOT and GOMODCACHE of the repository of dir, where gopls finds the standard library and the
// modules. The directories resolved the symlinks are also returned because gopls may return either path. Nothing is
// returned if go is not found.
func libraryRoots(ctx context.Context, dir string) ([]string, error) {
	cmd := exec.CommandContext(ctx, "go", "env", "GOROOT", "GOMODCACHE")
	cmd.Dir = dir
	out, err := cmd.Output()
	if errors.Is(err, exec.ErrNotFound) {
		return nil, nil
	} else if err != nil {
		return nil, xerrors.WithStack(err)
	}
	var roots []string
	for v := range strings.Lines(string(out)) {
		if v = strings.TrimRight(v, "\r\n"); v != "" {
			roots = append(roots, v)
		}
	}
	return withResolvedSymlinks(roots), nil
}

// libraryFile returns the directory of the libraries containing the absolute path file and the path relative to it.
func libraryFile(ctx context.Context, repoPath, file string) (string, string, error) {
	if filepath.IsAbs(file) {
		libraries, err := libraryRoots(ctx, repoPath)
		if err != nil {
			return "", "", connect.NewError(connect.CodeInternal, err)
		}
		if dir, rel, ok := relativeTo(libraries, file); ok {
			return dir, rel, nil
		}
	}
	return "", "", connect.NewError(connect.CodeInvalidArgument, xerrors.Newf("the file is outside of the repository and the libraries: %s", file))
}

// relativeTo returns the directory in dirs containing path and the path relative to it.
func relativeTo(dirs []string, path string) (string, string, bool) {
	for _, d := range dirs {
		if rel, err := filepath.Rel(d, path); err == nil && filepath.IsLocal(rel) {
			return d, rel, true
		}
	}
	return "", "", false
}

// withResolvedSymlinks returns dirs and the directories resolved the symlinks of them.
func withResolvedSymlinks(dirs []string) []string {
	res := slices.Clone(dirs)
	for _, v := range dirs {
		if resolved, err := filepath.EvalSymlinks(v); err == nil && resolved != v {
			res = append(res, resolved)
		}
	}
	return res
}

// openedRepository returns the repository only if it is opened. It prevents running jj in any directory.
func openedRepository(conf *config.File, path string) (*jujutsu.Repository, error) {
	c, err := conf.Load()
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	if !slices.ContainsFunc(c.Repositories, func(r *config.Repository) bool { return r.Path == path }) {
		return nil, connect.NewError(connect.CodeNotFound, xerrors.Newf("%s is not opened", path))
	}
	return jujutsu.NewRepository(path), nil
}

func toRepository(path string) *api.Repository {
	return api.Repository_builder{Path: new(path), Name: new(filepath.Base(path))}.Build()
}

func toCommit(c *jujutsu.Commit) *api.Commit {
	remotes := make([]*api.RemoteBookmark, 0, len(c.RemoteBookmarks))
	for _, v := range c.RemoteBookmarks {
		remotes = append(remotes, api.RemoteBookmark_builder{Name: new(v.Name), Remote: new(v.Remote)}.Build())
	}
	trailers := make([]*api.Trailer, 0, len(c.Trailers))
	for _, v := range c.Trailers {
		trailers = append(trailers, api.Trailer_builder{Key: new(v.Key), Value: new(v.Value)}.Build())
	}
	return api.Commit_builder{
		ChangeId:           new(c.ChangeID),
		ChangeIdPrefix:     new(c.ChangePrefix),
		CommitId:           new(c.CommitID),
		CommitIdPrefix:     new(c.CommitPrefix),
		Description:        new(c.Description),
		Author:             new(c.Author),
		Email:              new(c.Email),
		Timestamp:          new(c.Timestamp),
		CurrentWorkingCopy: new(c.CurrentWorkingCopy),
		Immutable:          new(c.Immutable),
		Conflict:           new(c.Conflict),
		Empty:              new(c.Empty),
		Divergent:          new(c.Divergent),
		Hidden:             new(c.Hidden),
		Parents:            c.Parents,
		LocalBookmarks:     c.LocalBookmarks,
		RemoteBookmarks:    remotes,
		Trailers:           trailers,
		WorkingCopies:      c.WorkingCopies,
		UnsyncedBookmarks:  c.UnsyncedBookmarks,
	}.Build()
}

// toJujutsuError returns the error of jj with the message of jj because it is mostly caused by the input (e.g. the
// invalid revset).
func toJujutsuError(err error) error {
	if jjErr, ok := errors.AsType[*jujutsu.Error](err); ok {
		return connect.NewError(connect.CodeInvalidArgument, errors.New(jjErr.Error()))
	}
	return connect.NewError(connect.CodeInternal, err)
}

// sameDir reports whether a and b are the same directory. jj returns the path whose symbolic links are resolved (e.g.
// /private/tmp on macOS).
func sameDir(a, b string) bool {
	ra, err := filepath.EvalSymlinks(a)
	if err != nil {
		ra = a
	}
	rb, err := filepath.EvalSymlinks(b)
	if err != nil {
		rb = b
	}
	return filepath.Clean(ra) == filepath.Clean(rb)
}

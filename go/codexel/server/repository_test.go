package server

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"connectrpc.com/connect"

	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/jujutsu"
	"go.f110.dev/mono/go/testing/assertion"
)

func newConfig(t *testing.T, paths ...string) *config.File {
	t.Helper()

	conf := config.NewFile(filepath.Join(t.TempDir(), "config.json"))
	err := conf.Update(func(c *config.Config) error {
		for _, v := range paths {
			c.Repositories = append(c.Repositories, &config.Repository{Path: v})
		}
		return nil
	})
	assertion.MustNoError(t, err)
	return conf
}

func TestListAndCloseRepositories(t *testing.T) {
	conf := newConfig(t, "/src/mono", "/src/ops")
	err := conf.Update(func(c *config.Config) error {
		c.Repositories[1].LocalMerge = true
		return nil
	})
	assertion.MustNoError(t, err)
	h := NewRepositoryHandler(conf)

	res, err := h.List(t.Context(), connect.NewRequest(&api.RequestListRepositories{}))
	assertion.MustNoError(t, err)
	assertion.MustLen(t, res.Msg.GetRepositories(), 2)
	assertion.Equal(t, res.Msg.GetRepositories()[0].GetPath(), "/src/mono")
	assertion.Equal(t, res.Msg.GetRepositories()[0].GetName(), "mono")
	assertion.False(t, res.Msg.GetRepositories()[0].GetLocalMerge())
	assertion.True(t, res.Msg.GetRepositories()[1].GetLocalMerge())

	_, err = h.Close(t.Context(), connect.NewRequest(api.RequestCloseRepository_builder{Path: new("/src/mono")}.Build()))
	assertion.MustNoError(t, err)
	c, err := conf.Load()
	assertion.MustNoError(t, err)
	assertion.MustLen(t, c.Repositories, 1)
	assertion.Equal(t, c.Repositories[0].Path, "/src/ops")
}

func TestListRepositoriesWithUnpushedCommits(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	mono, _ := newStackRepository(t)
	workspace := mono + "-x"
	runCommand(t, mono, "jj", "workspace", "add", "--name=x", "--revision=trunk()", workspace)
	ops := filepath.Join(filepath.Dir(mono), "ops")
	runCommand(t, filepath.Dir(mono), "jj", "git", "init", ops)
	assertion.MustNoError(t, os.WriteFile(filepath.Join(ops, "README"), []byte("init"), 0644))
	runCommand(t, ops, "jj", "commit", "--message=init")
	h := NewRepositoryHandler(newConfig(t, mono, workspace, ops))
	unpushed := func() []bool {
		res, err := h.List(t.Context(), connect.NewRequest(&api.RequestListRepositories{}))
		assertion.MustNoError(t, err)
		var v []bool
		for _, r := range res.Msg.GetRepositories() {
			v = append(v, r.GetUnpushed())
		}
		return v
	}

	assertion.Equal(t, unpushed(), []bool{false, false, false})

	assertion.MustNoError(t, os.WriteFile(filepath.Join(mono, "a"), []byte("a"), 0644))
	runCommand(t, mono, "jj", "util", "snapshot")
	assertion.Equal(t, unpushed(), []bool{true, false, false})

	runCommand(t, mono, "jj", "commit", "--message=a: Add")
	runCommand(t, mono, "jj", "bookmark", "set", "master", "--revision=@-")
	assertion.Equal(t, unpushed(), []bool{true, false, false})

	runCommand(t, mono, "jj", "git", "push", "--bookmark=master")
	assertion.Equal(t, unpushed(), []bool{false, false, false})
}

func TestOpenWorkspaceOpensRepository(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	repo, _ := newStackRepository(t)
	workspace := repo + "-x"
	runCommand(t, repo, "jj", "workspace", "add", "--name=x", workspace)
	conf := newConfig(t)
	h := NewRepositoryHandler(conf)

	res, err := h.Open(t.Context(), connect.NewRequest(api.RequestOpenRepository_builder{Path: new(workspace)}.Build()))
	assertion.MustNoError(t, err)
	assertion.Equal(t, res.Msg.GetRepository().GetPath(), repo)
	c, err := conf.Load()
	assertion.MustNoError(t, err)
	assertion.MustLen(t, c.Repositories, 1)
	assertion.Equal(t, c.Repositories[0].Path, repo)
}

func TestLogRejectsRepositoryNotOpened(t *testing.T) {
	h := NewRepositoryHandler(newConfig(t, "/src/mono"))

	_, err := h.Log(t.Context(), connect.NewRequest(api.RequestLog_builder{Path: new("/etc")}.Build()))
	assertion.MustError(t, err)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeNotFound)
}

func TestOperationRejectsRepositoryNotOpened(t *testing.T) {
	h := NewRepositoryHandler(newConfig(t, "/src/mono"))

	_, err := h.Undo(t.Context(), connect.NewRequest(api.RequestUndo_builder{Path: new("/etc")}.Build()))
	assertion.MustError(t, err)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeNotFound)
}

func TestRemoveWorkspaceRejectsOpenedWorkspace(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	repo, _ := newStackRepository(t)
	workspace := repo + "-x"
	runCommand(t, repo, "jj", "workspace", "add", "--name=x", workspace)
	h := NewRepositoryHandler(newConfig(t, repo, workspace))

	_, err := h.RemoveWorkspace(t.Context(), connect.NewRequest(api.RequestRemoveRepositoryWorkspace_builder{Path: new(repo), Name: new("x")}.Build()))
	assertion.MustError(t, err)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeFailedPrecondition)
	_, err = os.Stat(workspace)
	assertion.MustNoError(t, err)
}

func TestGetFileRejectsPathOutsideRepository(t *testing.T) {
	h := NewRepositoryHandler(newConfig(t, "/src/mono"))

	for _, file := range []string{"../ops/secret", "go/../../ops/secret", "/etc/passwd", ".."} {
		t.Run(file, func(t *testing.T) {
			_, err := h.GetFile(t.Context(), connect.NewRequest(api.RequestGetFile_builder{Path: new("/src/mono"), Revision: new("@"), File: new(file)}.Build()))
			assertion.MustError(t, err)
			connectErr, ok := errors.AsType[*connect.Error](err)
			assertion.True(t, ok)
			assertion.Equal(t, connectErr.Code(), connect.CodeInvalidArgument)
			assertion.Contains(t, connectErr.Message(), "outside of the repository")
		})
	}
}

func TestListAgentCommitsRequiresAgent(t *testing.T) {
	h := NewRepositoryHandler(newConfig(t, "/src/mono"))

	_, err := h.ListAgentCommits(t.Context(), connect.NewRequest(api.RequestListAgentCommits_builder{Cwd: new("/src/mono"), Kind: new("claude")}.Build()))
	assertion.MustError(t, err)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeInvalidArgument)
}

func TestListAgentCommitsSearchesAllRepositories(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	mono, _ := newStackRepository(t)
	workspace := mono + "-x"
	runCommand(t, mono, "jj", "workspace", "add", "--name=x", workspace)
	ops := filepath.Join(filepath.Dir(mono), "ops")
	runCommand(t, filepath.Dir(mono), "jj", "git", "init", ops)
	runCommand(t, mono, "jj", "commit", "--message=mono: Change\n\nAgent: claude\nAgent-Session: s1\n")
	runCommand(t, ops, "jj", "commit", "--message=ops: Change\n\nAgent: claude\nAgent-Session: s1\n")
	runCommand(t, ops, "jj", "commit", "--message=ops: Other\n\nAgent: claude\nAgent-Session: s2\n")
	h := NewRepositoryHandler(newConfig(t, ops, workspace, mono))

	res, err := h.ListAgentCommits(t.Context(), connect.NewRequest(api.RequestListAgentCommits_builder{
		Cwd:       new(mono),
		Kind:      new("claude"),
		SessionId: new("s1"),
	}.Build()))
	assertion.MustNoError(t, err)
	assertion.Equal(t, res.Msg.GetRepository().GetPath(), mono)
	repos := res.Msg.GetRepositories()
	assertion.MustLen(t, repos, 2)
	assertion.Equal(t, repos[0].GetRepository().GetPath(), mono)
	assertion.MustLen(t, repos[0].GetCommits(), 1)
	assertion.Equal(t, repos[0].GetCommits()[0].GetDescription(), "mono: Change")
	assertion.Equal(t, repos[1].GetRepository().GetPath(), ops)
	assertion.MustLen(t, repos[1].GetCommits(), 1)
	assertion.Equal(t, repos[1].GetCommits()[0].GetDescription(), "ops: Change")
}

func TestListAgentCommitsInWorkspace(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	repo, _ := newStackRepository(t)
	workspace := repo + "-x"
	runCommand(t, repo, "jj", "workspace", "add", "--name=x", workspace)
	runCommand(t, workspace, "jj", "commit", "--message=mono: Change\n\nAgent: claude\nAgent-Session: s1\n")
	h := NewRepositoryHandler(newConfig(t, repo))

	res, err := h.ListAgentCommits(t.Context(), connect.NewRequest(api.RequestListAgentCommits_builder{
		Cwd:       new(workspace),
		Kind:      new("claude"),
		SessionId: new("s1"),
	}.Build()))
	assertion.MustNoError(t, err)
	assertion.Equal(t, res.Msg.GetRepository().GetPath(), repo)
	assertion.MustLen(t, res.Msg.GetRepositories(), 1)
	assertion.MustLen(t, res.Msg.GetRepositories()[0].GetCommits(), 1)
}

func TestOpenAgentRepositories(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	conf := newConfig(t, "/src/mono")
	roots := map[string]string{"/src/mono/go": "/src/mono", "/src/ops": "/src/ops", "/src/ops/manifests": "/src/ops", home: home}
	repositoryRoot := func(_ context.Context, dir string) (string, error) {
		if v, ok := roots[dir]; ok {
			return v, nil
		}
		return "", errors.New("not a workspace")
	}

	err := openAgentRepositories(t.Context(), conf, []string{"/src/mono/go", "/src/ops/manifests", "/src/ops", "/tmp", home}, repositoryRoot)
	assertion.MustNoError(t, err)
	c, err := conf.Load()
	assertion.MustNoError(t, err)
	assertion.MustLen(t, c.Repositories, 2)
	assertion.Equal(t, c.Repositories[0].Path, "/src/mono")
	assertion.Equal(t, c.Repositories[1].Path, "/src/ops")
}

func TestToCommit(t *testing.T) {
	c := toCommit(&jujutsu.Commit{ChangeID: "abc", WorkingCopies: []string{"default", "second"}})
	assertion.Equal(t, c.GetChangeId(), "abc")
	assertion.Equal(t, c.GetWorkingCopies(), []string{"default", "second"})
}

func TestToConflictedFiles(t *testing.T) {
	files := toConflictedFiles([]jujutsu.ConflictedFile{{Path: "a.txt", Sides: 2}, {Path: "b.txt", Sides: 3}})
	assertion.MustLen(t, files, 2)
	assertion.Equal(t, files[0].GetPath(), "a.txt")
	assertion.Equal(t, files[0].GetSides(), int32(2))
	assertion.Equal(t, files[1].GetPath(), "b.txt")
	assertion.Equal(t, files[1].GetSides(), int32(3))
}

func TestSetLocalMerge(t *testing.T) {
	conf := newConfig(t, "/src/mono")
	h := NewRepositoryHandler(conf)

	_, err := h.SetLocalMerge(t.Context(), connect.NewRequest(api.RequestSetLocalMerge_builder{Path: new("/src/mono"), LocalMerge: new(true)}.Build()))
	assertion.MustNoError(t, err)
	c, err := conf.Load()
	assertion.MustNoError(t, err)
	assertion.True(t, c.Repositories[0].LocalMerge)

	_, err = h.SetLocalMerge(t.Context(), connect.NewRequest(api.RequestSetLocalMerge_builder{Path: new("/src/mono"), LocalMerge: new(false)}.Build()))
	assertion.MustNoError(t, err)
	c, err = conf.Load()
	assertion.MustNoError(t, err)
	assertion.False(t, c.Repositories[0].LocalMerge)

	_, err = h.SetLocalMerge(t.Context(), connect.NewRequest(api.RequestSetLocalMerge_builder{Path: new("/src/ops"), LocalMerge: new(true)}.Build()))
	assertion.Equal(t, connect.CodeOf(err), connect.CodeNotFound)
}

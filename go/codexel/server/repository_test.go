package server

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"connectrpc.com/connect"

	"go.f110.dev/mono/go/codexel/api"
	"go.f110.dev/mono/go/codexel/config"
	"go.f110.dev/mono/go/jujutsu"
	"go.f110.dev/mono/go/lsp"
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

func TestRemoveWorkspaceDeletesOutputBase(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}

	cases := []struct {
		Name     string
		File     string
		Script   string
		Commands string
		Output   string
	}{
		{Name: "Bazel", File: "MODULE.bazel", Commands: "clean --expunge\n"},
		{Name: "LegacyBazel", File: "WORKSPACE", Commands: "clean --expunge\n"},
		{Name: "NotBazel", File: "go.mod"},
		{Name: "DirectoryNamedWorkspace", File: "WORKSPACE/main.go"},
		{Name: "Failure", File: "MODULE.bazel", Script: "echo broken >&2; exit 1", Commands: "clean --expunge\n", Output: "broken"},
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			repo, _ := newStackRepository(t)
			workspace := repo + "-x"
			runCommand(t, repo, "jj", "workspace", "add", "--name=x", workspace)
			assertion.MustNoError(t, os.MkdirAll(filepath.Dir(filepath.Join(workspace, tc.File)), 0755))
			assertion.MustNoError(t, os.WriteFile(filepath.Join(workspace, tc.File), nil, 0644))
			bin := t.TempDir()
			commands := filepath.Join(bin, "commands")
			script := "#!/bin/sh\n[ \"$(pwd -P)\" = '" + workspace + "' ] || exit 1\necho \"$@\" >> '" + commands + "'\n" + tc.Script + "\n"
			assertion.MustNoError(t, os.WriteFile(filepath.Join(bin, "bazel"), []byte(script), 0755))
			t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
			h := NewRepositoryHandler(newConfig(t, repo))

			res, err := h.RemoveWorkspace(t.Context(), connect.NewRequest(api.RequestRemoveRepositoryWorkspace_builder{Path: new(repo), Name: new("x")}.Build()))
			assertion.MustNoError(t, err)
			assertion.Contains(t, res.Msg.GetOutput(), tc.Output)
			_, err = os.Stat(workspace)
			assertion.True(t, os.IsNotExist(err))
			got, err := os.ReadFile(commands)
			if tc.Commands != "" {
				assertion.MustNoError(t, err)
			}
			assertion.Equal(t, string(got), tc.Commands)
		})
	}
}

func TestGetFileRejectsPathOutsideRepository(t *testing.T) {
	repo := t.TempDir()
	h := NewRepositoryHandler(newConfig(t, repo))

	for _, file := range []string{"../ops/secret", "go/../../ops/secret", "/etc/passwd", ".."} {
		t.Run(file, func(t *testing.T) {
			_, err := h.GetFile(t.Context(), connect.NewRequest(api.RequestGetFile_builder{Path: new(repo), Revision: new("@"), File: new(file)}.Build()))
			assertion.MustError(t, err)
			connectErr, ok := errors.AsType[*connect.Error](err)
			assertion.True(t, ok)
			assertion.Equal(t, connectErr.Code(), connect.CodeInvalidArgument)
			assertion.Contains(t, connectErr.Message(), "outside of the repository")
		})
	}
}

func TestGetFileReadsLibrary(t *testing.T) {
	if _, err := exec.LookPath("go"); err != nil {
		t.Skipf("Skip %s because go is not found", t.Name())
	}
	modCache := t.TempDir()
	t.Setenv("GOMODCACHE", modCache)
	assertion.MustNoError(t, os.MkdirAll(filepath.Join(modCache, "example.com", "x@v1.0.0"), 0755))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(modCache, "example.com", "x@v1.0.0", "x.go"), []byte("package x\n"), 0644))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(filepath.Dir(modCache), "secret"), []byte("secret"), 0644))
	repo := t.TempDir()
	h := NewRepositoryHandler(newConfig(t, repo))
	get := func(file string) (*connect.Response[api.ResponseGetFile], error) {
		return h.GetFile(t.Context(), connect.NewRequest(api.RequestGetFile_builder{Path: new(repo), Revision: new("@"), File: new(file)}.Build()))
	}

	res, err := get(filepath.Join(modCache, "example.com", "x@v1.0.0", "x.go"))
	assertion.MustNoError(t, err)
	assertion.Equal(t, string(res.Msg.GetContent()), "package x\n")

	_, err = get(modCache + "/../secret")
	assertion.MustError(t, err)
	assertion.Equal(t, connect.CodeOf(err), connect.CodeInvalidArgument)
}

func TestSearchFiles(t *testing.T) {
	repo, _ := newStackRepository(t)
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "a.go"), []byte("package a\n\nfunc (a) Foo() {}\n"), 0644))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "many.txt"), []byte(strings.Repeat("x\n", maxSearchMatches+1)), 0644))
	runCommand(t, repo, "jj", "util", "snapshot")
	h := NewRepositoryHandler(newConfig(t, repo))

	search := func(pattern string, regex bool) (*api.ResponseSearchFiles, error) {
		res, err := h.SearchFiles(t.Context(), connect.NewRequest(api.RequestSearchFiles_builder{
			Path: new(repo), Revision: new("@"), Pattern: new(pattern), Regex: new(regex),
		}.Build()))
		if err != nil {
			return nil, err
		}
		return res.Msg, nil
	}

	res, err := search("(a)", false)
	assertion.MustNoError(t, err)
	assertion.MustLen(t, res.GetMatches(), 1)
	assertion.Equal(t, res.GetMatches()[0].GetFile(), "a.go")
	assertion.Equal(t, res.GetMatches()[0].GetLine(), int32(3))
	assertion.Equal(t, res.GetMatches()[0].GetText(), "func (a) Foo() {}")
	assertion.False(t, res.GetTruncated())

	res, err = search("^package|Fo+", true)
	assertion.MustNoError(t, err)
	assertion.MustLen(t, res.GetMatches(), 2)

	res, err = search("x", false)
	assertion.MustNoError(t, err)
	assertion.MustLen(t, res.GetMatches(), maxSearchMatches)
	assertion.True(t, res.GetTruncated())

	_, err = search("(", true)
	assertion.MustError(t, err)

	_, err = search("", false)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeInvalidArgument)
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

func TestFindLocationsRejectsUnsupportedFile(t *testing.T) {
	repo := t.TempDir()
	h := NewRepositoryHandler(newConfig(t, repo))

	cases := []struct {
		file    string
		message string
	}{
		{file: "../ops/main.go", message: "outside of the repository"},
		{file: "/etc/main.go", message: "outside of the repository"},
		{file: "README.md", message: "only the Go files"},
	}
	for _, tc := range cases {
		t.Run(tc.file, func(t *testing.T) {
			req := api.RequestFindLocations_builder{
				Path:     new(repo),
				Revision: new("abc"),
				File:     new(tc.file),
				Line:     new(int32(1)),
				Kind:     new(api.LocationKind_LOCATION_KIND_DEFINITION),
			}.Build()
			_, err := h.FindLocations(t.Context(), connect.NewRequest(req))
			assertion.MustError(t, err)
			connectErr, ok := errors.AsType[*connect.Error](err)
			assertion.True(t, ok)
			assertion.Equal(t, connectErr.Code(), connect.CodeInvalidArgument)
			assertion.Contains(t, connectErr.Message(), tc.message)
		})
	}
}

func TestFindLocations(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}
	if _, err := exec.LookPath("gopls"); err != nil {
		t.Skipf("Skip %s because gopls is not found", t.Name())
	}

	repo, _ := newStackRepository(t)
	writeFile := func(name, content string) {
		assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, name), []byte(content), 0644))
	}
	writeFile("go.mod", "module example.com/x\n\ngo 1.21\n")
	writeFile("a.go", "package x\n\ntype Greeter interface {\n\tGreet() string\n}\n\ntype english struct{}\n\n"+
		"func (english) Greet() string { return \"hello\" }\n\nfunc Hello() string { return english{}.Greet() }\n")
	writeFile("b.go", "package x\n\nfunc Use() string { return Hello() }\n")
	h := NewRepositoryHandler(newConfig(t, repo))
	t.Cleanup(func() {
		for _, v := range h.languageServers {
			_ = v.client.Close()
		}
	})
	workingCopy := func() string {
		return runCommand(t, repo, "jj", "log", "--no-graph", "--revisions=@", "--template=commit_id.short()")
	}
	find := func(revision, file string, line, character int32, kind api.LocationKind) ([]*api.SourceLocation, error) {
		req := api.RequestFindLocations_builder{
			Path:      new(repo),
			Revision:  new(revision),
			File:      new(file),
			Line:      new(line),
			Character: new(character),
			Kind:      new(kind),
		}.Build()
		res, err := h.FindLocations(t.Context(), connect.NewRequest(req))
		if err != nil {
			return nil, err
		}
		return res.Msg.GetLocations(), nil
	}
	type location struct {
		File       string
		Line       int32
		Start, End int32
		Text       string
	}
	toLocations := func(l []*api.SourceLocation) []location {
		var v []location
		for _, x := range l {
			v = append(v, location{File: x.GetFile(), Line: x.GetLine(), Start: x.GetStartCharacter(), End: x.GetEndCharacter(), Text: x.GetText()})
		}
		return v
	}

	wc := workingCopy()
	got, err := find(wc, "b.go", 3, 27, api.LocationKind_LOCATION_KIND_DEFINITION)
	assertion.MustNoError(t, err)
	assertion.Equal(t, toLocations(got), []location{{File: "a.go", Line: 11, Start: 5, End: 10, Text: "func Hello() string { return english{}.Greet() }"}})

	got, err = find(wc, "a.go", 3, 5, api.LocationKind_LOCATION_KIND_IMPLEMENTATION)
	assertion.MustNoError(t, err)
	assertion.Equal(t, toLocations(got), []location{{File: "a.go", Line: 7, Start: 5, End: 12, Text: "type english struct{}"}})

	got, err = find(wc, "a.go", 11, 5, api.LocationKind_LOCATION_KIND_REFERENCE)
	assertion.MustNoError(t, err)
	assertion.Equal(t, toLocations(got), []location{{File: "b.go", Line: 3, Start: 27, End: 32, Text: "func Use() string { return Hello() }"}})

	writeFile("c.go", "package x\n\nvar greeting = Hello()\n")
	newWorkingCopy := workingCopy()
	_, err = find(wc, "a.go", 11, 5, api.LocationKind_LOCATION_KIND_REFERENCE)
	assertion.MustError(t, err)
	connectErr, ok := errors.AsType[*connect.Error](err)
	assertion.True(t, ok)
	assertion.Equal(t, connectErr.Code(), connect.CodeFailedPrecondition)

	got, err = find(newWorkingCopy, "a.go", 11, 5, api.LocationKind_LOCATION_KIND_REFERENCE)
	assertion.MustNoError(t, err)
	assertion.Equal(t, toLocations(got), []location{
		{File: "b.go", Line: 3, Start: 27, End: 32, Text: "func Use() string { return Hello() }"},
		{File: "c.go", Line: 3, Start: 15, End: 20, Text: "var greeting = Hello()"},
	})

	writeFile("d.go", "package x\n\nimport \"strings\"\n\nvar upper = strings.ToUpper(\"a\")\n")
	wc = workingCopy()
	got, err = find(wc, "d.go", 5, 22, api.LocationKind_LOCATION_KIND_DEFINITION)
	assertion.MustNoError(t, err)
	assertion.MustLen(t, got, 1)
	assertion.True(t, filepath.IsAbs(got[0].GetFile()))
	assertion.True(t, strings.HasSuffix(got[0].GetFile(), "/src/strings/strings.go"))
	assertion.Contains(t, got[0].GetText(), "func ToUpper(")

	got, err = find(wc, got[0].GetFile(), got[0].GetLine(), got[0].GetStartCharacter(), api.LocationKind_LOCATION_KIND_REFERENCE)
	assertion.MustNoError(t, err)
	assertion.True(t, slices.ContainsFunc(got, func(l *api.SourceLocation) bool { return l.GetFile() == "d.go" }))
}

func TestGetSemanticTokens(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}
	if _, err := exec.LookPath("gopls"); err != nil {
		t.Skipf("Skip %s because gopls is not found", t.Name())
	}

	repo, _ := newStackRepository(t)
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "go.mod"), []byte("module example.com/x\n\ngo 1.21\n"), 0644))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "a.go"),
		[]byte("package x\n\nimport \"strings\"\n\nfunc Upper(s string) string { v := strings.ToUpper(s); return v }\n"), 0644))
	h := NewRepositoryHandler(newConfig(t, repo))
	t.Cleanup(func() {
		for _, v := range h.languageServers {
			_ = v.client.Close()
		}
	})
	wc := runCommand(t, repo, "jj", "log", "--no-graph", "--revisions=@", "--template=commit_id.short()")

	req := api.RequestGetSemanticTokens_builder{Path: new(repo), Revision: new(wc), File: new("a.go")}.Build()
	res, err := h.GetSemanticTokens(t.Context(), connect.NewRequest(req))
	assertion.MustNoError(t, err)
	type token struct {
		Start, End int32
		Type       string
	}
	var got []token
	for _, v := range res.Msg.GetTokens() {
		if v.GetLine() == 5 && slices.Contains([]string{"namespace", "parameter", "variable"}, v.GetType()) {
			got = append(got, token{Start: v.GetStartCharacter(), End: v.GetEndCharacter(), Type: v.GetType()})
		}
	}
	assertion.Equal(t, got, []token{
		{Start: 11, End: 12, Type: "parameter"},
		{Start: 30, End: 31, Type: "variable"},
		{Start: 35, End: 42, Type: "namespace"},
		{Start: 51, End: 52, Type: "parameter"},
		{Start: 62, End: 63, Type: "variable"},
	})
}

func TestGetDocumentSymbols(t *testing.T) {
	if *jjBinaryPath == "" {
		t.Skipf("Skip %s because -test.jj-binary is not set", t.Name())
	}
	if _, err := exec.LookPath("gopls"); err != nil {
		t.Skipf("Skip %s because gopls is not found", t.Name())
	}

	repo, _ := newStackRepository(t)
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "go.mod"), []byte("module example.com/x\n\ngo 1.21\n"), 0644))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "a.go"), []byte(`package x

type List[T any] struct {
	values []T
	Name   string
}

func New() *List[int] { return nil }

func (l *List[T]) Push(v T) {}

func (l List[T]) Len() int { return 0 }

func (o *Other) Do() {}

const Version = "1"
`), 0644))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(repo, "b.go"), []byte("package x\n\ntype Other struct{}\n"), 0644))
	h := NewRepositoryHandler(newConfig(t, repo))
	t.Cleanup(func() {
		for _, v := range h.languageServers {
			_ = v.client.Close()
		}
	})
	wc := runCommand(t, repo, "jj", "log", "--no-graph", "--revisions=@", "--template=commit_id.short()")

	req := api.RequestGetDocumentSymbols_builder{Path: new(repo), Revision: new(wc), File: new("a.go")}.Build()
	res, err := h.GetDocumentSymbols(t.Context(), connect.NewRequest(req))
	assertion.MustNoError(t, err)
	type symbol struct {
		Name     string
		Kind     string
		Line     int32
		Start    int32
		End      int32
		Children []symbol
	}
	var toSymbols func([]*api.DocumentSymbol) []symbol
	toSymbols = func(symbols []*api.DocumentSymbol) []symbol {
		var res []symbol
		for _, v := range symbols {
			res = append(res, symbol{
				Name:     v.GetName(),
				Kind:     v.GetKind(),
				Line:     v.GetLine(),
				Start:    v.GetStartCharacter(),
				End:      v.GetEndCharacter(),
				Children: toSymbols(v.GetChildren()),
			})
		}
		return res
	}
	assertion.Equal(t, toSymbols(res.Msg.GetSymbols()), []symbol{
		{Name: "Version", Kind: "constant", Line: 16, Start: 6, End: 13},
		{Name: "List", Kind: "struct", Line: 3, Start: 5, End: 9, Children: []symbol{
			{Name: "Name", Kind: "field", Line: 5, Start: 1, End: 5},
			{Name: "values", Kind: "field", Line: 4, Start: 1, End: 7},
			{Name: "Len", Kind: "method", Line: 12, Start: 17, End: 20},
			{Name: "Push", Kind: "method", Line: 10, Start: 18, End: 22},
		}},
		{Name: "(*Other).Do", Kind: "method", Line: 14, Start: 16, End: 18},
		{Name: "New", Kind: "function", Line: 8, Start: 5, End: 8},
	})
}

func TestFileEvents(t *testing.T) {
	diffs := []*jujutsu.FileDiff{
		{Path: "a.go", Status: jujutsu.FileStatusModified},
		{Path: "b.go", Status: jujutsu.FileStatusAdded},
		{Path: "c.go", Status: jujutsu.FileStatusDeleted},
		{Path: "e.go", OldPath: "d.go", Status: jujutsu.FileStatusRenamed},
	}

	assertion.Equal(t, fileEvents("/src/mono", diffs), []lsp.FileEvent{
		{Path: "/src/mono/a.go", Type: lsp.FileChanged},
		{Path: "/src/mono/b.go", Type: lsp.FileCreated},
		{Path: "/src/mono/c.go", Type: lsp.FileDeleted},
		{Path: "/src/mono/d.go", Type: lsp.FileDeleted},
		{Path: "/src/mono/e.go", Type: lsp.FileCreated},
	})
}

func TestToSourceLocations(t *testing.T) {
	root := t.TempDir()
	assertion.MustNoError(t, os.MkdirAll(filepath.Join(root, "pkg"), 0755))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(root, "pkg", "a.go"), []byte("package pkg\r\n\r\nfunc 日本語() {}\r\n"), 0644))
	goroot := t.TempDir()
	assertion.MustNoError(t, os.MkdirAll(filepath.Join(goroot, "src", "fmt"), 0755))
	assertion.MustNoError(t, os.WriteFile(filepath.Join(goroot, "src", "fmt", "print.go"), []byte("package fmt\n\nfunc Println() {}\n"), 0644))

	got, err := toSourceLocations(root, []string{goroot}, []lsp.Location{
		{Path: filepath.Join(root, "pkg", "a.go"), StartLine: 2, StartCharacter: 5, EndLine: 2, EndCharacter: 8},
		{Path: filepath.Join(root, "pkg", "a.go"), StartLine: 2, StartCharacter: 0, EndLine: 3, EndCharacter: 0},
		{Path: filepath.Join(goroot, "src", "fmt", "print.go"), StartLine: 2, StartCharacter: 5, EndLine: 2, EndCharacter: 12},
		{Path: "/usr/local/go/src/fmt/print.go", StartLine: 1, StartCharacter: 0, EndLine: 1, EndCharacter: 1},
	})
	assertion.MustNoError(t, err)
	assertion.MustLen(t, got, 3)
	assertion.Equal(t, got[0].GetFile(), "pkg/a.go")
	assertion.Equal(t, got[0].GetLine(), int32(3))
	assertion.Equal(t, got[0].GetStartCharacter(), int32(5))
	assertion.Equal(t, got[0].GetEndCharacter(), int32(8))
	assertion.Equal(t, got[0].GetText(), "func 日本語() {}")
	assertion.Equal(t, got[1].GetEndCharacter(), int32(13))
	assertion.Equal(t, got[2].GetFile(), filepath.ToSlash(filepath.Join(goroot, "src", "fmt", "print.go")))
	assertion.Equal(t, got[2].GetText(), "func Println() {}")
}

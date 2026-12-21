package git

import (
	"context"
	"net"
	"path/filepath"
	"testing"
	"time"

	goGit "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/go-git/go-git/v5/plumbing/storer"
	"github.com/go-git/go-git/v5/storage/filesystem"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/grpc/test/bufconn"

	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/storage"
)

func TestListRepositories(t *testing.T) {
	mockStorage := storage.NewMock()
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": makeSourceRepository(t), "test/test2": makeSourceRepository(t)})
	gitData := gitapi.NewGitDataClient(conn)

	res, err := gitData.ListRepositories(context.Background(), &gitapi.RequestListRepositories{})
	require.NoError(t, err)
	assert.Len(t, res.Repositories, 2)
	// The order of repositories must be stable (sorted by name) regardless of map iteration order.
	assert.Equal(t, "test1", res.Repositories[0].Name)
	assert.Equal(t, "test2", res.Repositories[1].Name)
}

func TestDataServiceRepositoriesFromProvider(t *testing.T) {
	provider := NewStaticRepositoryProvider(nil)
	svc, err := NewDataService(&ObjectStorageBackend{Client: storage.NewMock()}, nil, provider)
	require.NoError(t, err)

	_, err = svc.ListReferences(t.Context(), &gitapi.RequestListReferences{Repo: "test1"})
	require.Error(t, err)

	provider.repos = []*RepositoryConfig{{Name: "test1", goGit: makeSourceRepository(t)}}
	refs, err := svc.ListReferences(t.Context(), &gitapi.RequestListReferences{Repo: "test1"})
	require.NoError(t, err)
	assert.NotEmpty(t, refs.Refs)

	provider.repos = append(provider.repos, &RepositoryConfig{Name: "test2", goGit: makeSourceRepository(t)})
	res, err := svc.ListRepositories(t.Context(), &gitapi.RequestListRepositories{})
	require.NoError(t, err)
	require.Len(t, res.Repositories, 2)
	assert.Equal(t, "test1", res.Repositories[0].Name)
	assert.Equal(t, "test2", res.Repositories[1].Name)
}

func TestListReferences(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	res, err := gitData.ListReferences(context.Background(), &gitapi.RequestListReferences{Repo: "test1"})
	require.NoError(t, err)
	assert.Len(t, res.Refs, 2)

	v, _ := repo.References()
	var expectRefs []string
	err = v.ForEach(func(ref *plumbing.Reference) error {
		expectRefs = append(expectRefs, ref.Name().String())
		return nil
	})
	require.NoError(t, err)
	refs := make(map[string]*gitapi.Reference)
	for _, v := range res.Refs {
		refs[v.Name] = v
	}
	for _, expectRef := range expectRefs {
		assert.Contains(t, refs, expectRef)
	}
	assert.Equal(t, "refs/heads/master", refs["HEAD"].Target)
}

func TestGetCommit(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	ref, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)
	commit, err := gitData.GetCommit(context.Background(), &gitapi.RequestGetCommit{Repo: "test1", Sha: ref.Hash().String()})
	require.NoError(t, err)
	assert.Equal(t, ref.Hash().String(), commit.Commit.Sha)
	assert.NotEmpty(t, commit.Commit.Tree)
	assert.NotEmpty(t, commit.Commit.Message)
	assert.NotNil(t, commit.Commit.Author)
	assert.NotNil(t, commit.Commit.Committer)

	_, err = gitData.GetCommit(context.Background(), &gitapi.RequestGetCommit{Repo: "test1", Sha: "0123456789abcdef0123456789abcdef01234567"})
	assert.Equal(t, codes.NotFound, status.Code(err))
	_, err = gitData.GetCommit(context.Background(), &gitapi.RequestGetCommit{Repo: "unknown", Sha: ref.Hash().String()})
	assert.Equal(t, codes.NotFound, status.Code(err))
}

func TestGetRepositoryStatistics(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	ref, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)

	res, err := gitData.GetRepositoryStatistics(context.Background(), &gitapi.RequestGetRepositoryStatistics{Repo: "test1"})
	require.NoError(t, err)
	require.NotNil(t, res.HeadCommit)
	assert.Equal(t, ref.Hash().String(), res.HeadCommit.Sha)
	assert.Equal(t, "Init", res.HeadCommit.Message)
	require.NotNil(t, res.HeadCommit.Committer)
	assert.NotNil(t, res.HeadCommit.Committer.When)
}

func TestGetTree(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	ref, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)
	commit, err := repo.CommitObject(ref.Hash())
	require.NoError(t, err)
	tree, err := gitData.GetTree(context.Background(), &gitapi.RequestGetTree{Repo: "test1", Sha: commit.TreeHash.String(), Path: "/"})
	require.NoError(t, err)
	assert.Equal(t, commit.TreeHash.String(), tree.Sha)
	files := make(map[string]*gitapi.TreeEntry)
	for _, v := range tree.Tree {
		files[v.Path] = v
	}
	assert.Contains(t, files, "README.md")
}

func TestGetBlob(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	ref, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)
	commit, err := repo.CommitObject(ref.Hash())
	require.NoError(t, err)
	tree, err := commit.Tree()
	require.NoError(t, err)

	var blobHash, expectContent string
	err = tree.Files().ForEach(func(file *object.File) error {
		if file.Name == "README.md" {
			blobHash = file.Hash.String()
			expectContent, err = file.Contents()
			if err != nil {
				return err
			}
			return storer.ErrStop
		}
		return nil
	})
	require.NoError(t, err)
	require.NotEmpty(t, blobHash)

	blob, err := gitData.GetBlob(context.Background(), &gitapi.RequestGetBlob{Repo: "test1", Sha: blobHash})
	require.NoError(t, err)
	assert.Equal(t, blobHash, blob.Sha)
	assert.Equal(t, string(blob.Content), expectContent)
}

func TestListTag(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	masterRef, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)
	_, err = repo.CreateTag("tag1", masterRef.Hash(), nil)
	require.NoError(t, err)

	tags, err := gitData.ListTag(context.Background(), &gitapi.RequestListTag{Repo: "test1"})
	require.NoError(t, err)
	if assert.Len(t, tags.Tags, 1) {
		tag := tags.Tags[0]
		assert.Equal(t, "refs/tags/tag1", tag.Name)
		assert.Equal(t, masterRef.Hash().String(), tag.Hash)
	}
}

func TestListBranch(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	masterRef, err := repo.Reference(plumbing.NewBranchReferenceName("master"), false)
	require.NoError(t, err)
	err = repo.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("foobar"), masterRef.Hash()))
	require.NoError(t, err)

	branches, err := gitData.ListBranch(context.Background(), &gitapi.RequestListBranch{Repo: "test1"})
	require.NoError(t, err)
	if assert.Len(t, branches.Branches, 2) {
		b := make(map[string]*gitapi.Reference)
		for _, v := range branches.Branches {
			b[v.Name] = v
		}

		assert.Contains(t, b, "refs/heads/foobar")
		assert.Contains(t, b, "refs/heads/master")
		assert.Equal(t, b["refs/heads/master"].Hash, b["refs/heads/foobar"].Hash)
	}
}

func TestGetReference(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	ref, err := gitData.GetReference(context.Background(), &gitapi.RequestGetReference{Repo: "test1", Ref: plumbing.NewBranchReferenceName("master").String()})
	require.NoError(t, err)
	assert.Equal(t, "refs/heads/master", ref.Ref.Name)
}

func TestGetFile(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	file, err := gitData.GetFile(context.Background(), &gitapi.RequestGetFile{Repo: "test1", Ref: plumbing.NewBranchReferenceName("master").String(), Path: "README.md"})
	require.NoError(t, err)
	assert.NotEmpty(t, file.Content)
	assert.Equal(t, "https://raw.githubusercontent.com/f110/test-repo/refs/heads/master/README.md", file.RawUrl)
	assert.Equal(t, "https://github.com/f110/test-repo/edit/refs/heads/master/README.md", file.EditUrl)
	assert.NotEmpty(t, file.Sha)
}

func TestStat(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	cases := []struct {
		Path string
		Name string
		Mode filemode.FileMode
	}{
		{
			Path: "",
			Name: "",
			Mode: filemode.Dir,
		},
		{
			Path: "/",
			Name: "",
			Mode: filemode.Dir,
		},
		{
			Path: "README.md",
			Name: "README.md",
			Mode: filemode.Regular,
		},
		{
			Path: "/README.md",
			Name: "README.md",
			Mode: filemode.Regular,
		},
		{
			Path: "docs",
			Name: "docs",
			Mode: filemode.Dir,
		},
		{
			Path: "docs/",
			Name: "docs",
			Mode: filemode.Dir,
		},
		{
			Path: "docs/README.md",
			Name: "docs/README.md",
			Mode: filemode.Regular,
		},
	}

	for _, tc := range cases {
		t.Run(tc.Path, func(t *testing.T) {
			stat, err := gitData.Stat(context.Background(), &gitapi.RequestStat{
				Repo: "test1",
				Ref:  plumbing.NewBranchReferenceName("master").String(),
				Path: tc.Path,
			})
			require.NoError(t, err)
			assert.Equal(t, tc.Name, stat.Name)
			assert.Equal(t, uint32(tc.Mode), stat.Mode)
			assert.NotEmpty(t, stat.Hash)
		})
	}
}

func TestDataServiceWithDatabase(t *testing.T) {
	sourceRepo := makeSourceRepository(t)
	repoPath := sourceRepo.Storer.(*filesystem.Storage).Filesystem().Root()
	provider := NewStaticRepositoryProvider([]*RepositoryConfig{{Name: "test1", URL: repoPath}})
	svc, err := NewDataService(&DatabaseBackend{Conn: newTestDatabase(t)}, nil, provider)
	require.NoError(t, err)

	res, err := svc.ListRepositories(t.Context(), &gitapi.RequestListRepositories{})
	require.NoError(t, err)
	require.Len(t, res.Repositories, 1)
	assert.Equal(t, "test1", res.Repositories[0].Name)
	assert.Equal(t, "master", res.Repositories[0].DefaultBranch)

	file, err := svc.GetFile(t.Context(), &gitapi.RequestGetFile{Repo: "test1", Ref: plumbing.NewBranchReferenceName("master").String(), Path: "docs/design/README.md"})
	require.NoError(t, err)
	assert.Equal(t, "design", string(file.Content))

	tree, err := svc.GetTree(t.Context(), &gitapi.RequestGetTree{Repo: "test1", Ref: plumbing.NewBranchReferenceName("master").String(), Path: "/", Recursive: true})
	require.NoError(t, err)
	var paths []string
	for _, v := range tree.Tree {
		paths = append(paths, v.Path)
	}
	assert.ElementsMatch(t, []string{"README.md", "docs", "docs/README.md", "docs/design", "docs/design/README.md"}, paths)
}

func TestDataServiceWithDatabaseNotCloned(t *testing.T) {
	sourceRepo := makeSourceRepository(t)
	repoPath := sourceRepo.Storer.(*filesystem.Storage).Filesystem().Root()
	conn := newTestDatabase(t)
	_, err := (&DatabaseBackend{Conn: conn}).Open(t.Context(), &RepositoryConfig{Name: "cloned", URL: repoPath}, nil, 10*time.Second)
	require.NoError(t, err)
	provider := NewStaticRepositoryProvider([]*RepositoryConfig{{Name: "cloned", URL: repoPath}, {Name: "not-cloned", URL: repoPath}})
	svc, err := NewDataService(&DatabaseBackend{Conn: conn, DisableClone: true}, nil, provider)
	require.NoError(t, err)

	res, err := svc.ListRepositories(t.Context(), &gitapi.RequestListRepositories{})
	require.NoError(t, err)
	require.Len(t, res.Repositories, 1)
	assert.Equal(t, "cloned", res.Repositories[0].Name)

	_, err = svc.GetRepository(t.Context(), &gitapi.RequestGetRepository{Repo: "not-cloned"})
	assert.Equal(t, codes.Unavailable, status.Code(err))
}

func startServer(t *testing.T, st *storage.Mock, repos map[string]*goGit.Repository) *grpc.ClientConn {
	repo := make(map[string]*goGit.Repository)
	for k, v := range repos {
		_, name := filepath.Split(k)
		registerToStorage(t, st, v, k)
		repo[name] = v
	}

	lis := bufconn.Listen(1024 * 1024)
	s := grpc.NewServer()
	svc, err := NewDataServiceWithGoGit(repo)
	require.NoError(t, err)
	gitapi.RegisterGitDataServer(s, svc)
	go func() {
		if err := s.Serve(lis); err != nil {
			require.NoError(t, err)
		}
	}()
	t.Cleanup(func() {
		s.Stop()
	})

	conn, err := grpc.Dial("bufnet", grpc.WithContextDialer(func(_ context.Context, _ string) (net.Conn, error) {
		return lis.Dial()
	}), grpc.WithTransportCredentials(insecure.NewCredentials()))
	require.NoError(t, err)

	return conn
}

func TestGetCommitWithChangeId(t *testing.T) {
	mockStorage := storage.NewMock()
	repo := makeSourceRepository(t)
	head, err := repo.Head()
	require.NoError(t, err)
	base, err := repo.CommitObject(head.Hash())
	require.NoError(t, err)
	c := *base
	c.ExtraHeaders = []object.ExtraHeader{{Key: "change-id", Value: "zyxwvutsrqponmlkzyxwvutsrqponmlk"}}
	obj := repo.Storer.NewEncodedObject()
	require.NoError(t, c.Encode(obj))
	h, err := repo.Storer.SetEncodedObject(obj)
	require.NoError(t, err)

	conn := startServer(t, mockStorage, map[string]*goGit.Repository{"test/test1": repo})
	gitData := gitapi.NewGitDataClient(conn)

	commit, err := gitData.GetCommit(context.Background(), &gitapi.RequestGetCommit{Repo: "test1", Sha: h.String()})
	require.NoError(t, err)
	assert.Equal(t, "zyxwvutsrqponmlkzyxwvutsrqponmlk", commit.Commit.ChangeId)

	commit, err = gitData.GetCommit(context.Background(), &gitapi.RequestGetCommit{Repo: "test1", Sha: head.Hash().String()})
	require.NoError(t, err)
	assert.Empty(t, commit.Commit.ChangeId)
}

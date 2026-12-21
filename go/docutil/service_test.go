package docutil

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.f110.dev/xerrors"
	"google.golang.org/grpc"

	"go.f110.dev/mono/go/git/api"
)

func TestDocSearchService(t *testing.T) {
	doc := `# Test document
[Link](https://example.com)

https://example.com/autolink

[Anchor](#anchor)
`
	service := NewDocSearchService(&mockGitClient{Blobs: map[string]string{"README.md": doc}}, nil)
	err := service.scanRepository(context.Background(), &gitapi.Repository{Name: "test", DefaultBranch: "master"}, 1)
	require.NoError(t, err)
}

func TestCitedLink(t *testing.T) {
	blobs := map[string]string{
		"docs/README.md": `# README
- [Page 1](page1.md)
- [Issue 1](https://github.com/f110/mono/issues/1)
`,
		"docs/page1.md": "# Page 1",
		"README.md": `# Top README
- [docs](./docs/README.md)`,
	}
	service := NewDocSearchService(&mockGitClient{Blobs: blobs}, nil)
	err := service.scanRepository(
		context.Background(),
		&gitapi.Repository{
			Name:          "mono",
			DefaultBranch: "master",
			Url:           "https://github.com/f110/mono",
		},
		1,
	)
	require.NoError(t, err)
	service.interpolateCitedLinks()

	if assert.Len(t, service.data["mono"].Pages["docs/README.md"].LinkOut, 2) {
		out := service.data["mono"].Pages["docs/README.md"].LinkOut
		assert.Equal(t, "docs/page1.md", out[0].Destination)
		assert.Equal(t, "https://github.com/f110/mono/issues/1", out[1].Destination)
	}
	assert.Len(t, service.data["mono"].Pages["docs/README.md"].LinkIn, 1)
	assert.Len(t, service.data["mono"].Pages["docs/page1.md"].LinkIn, 1)
}

type mockGitClient struct {
	Blobs map[string]string

	treeEntry []*gitapi.TreeEntry
}

func (m *mockGitClient) ListRepositories(ctx context.Context, in *gitapi.RequestListRepositories, opts ...grpc.CallOption) (*gitapi.ResponseListRepositories, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) ListReferences(ctx context.Context, in *gitapi.RequestListReferences, opts ...grpc.CallOption) (*gitapi.ResponseListReferences, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) GetRepository(ctx context.Context, in *gitapi.RequestGetRepository, opts ...grpc.CallOption) (*gitapi.ResponseGetRepository, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) GetReference(ctx context.Context, in *gitapi.RequestGetReference, opts ...grpc.CallOption) (*gitapi.ResponseGetReference, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) GetCommit(ctx context.Context, in *gitapi.RequestGetCommit, opts ...grpc.CallOption) (*gitapi.ResponseGetCommit, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) GetTree(ctx context.Context, in *gitapi.RequestGetTree, opts ...grpc.CallOption) (*gitapi.ResponseGetTree, error) {
	if m.treeEntry != nil {
		return &gitapi.ResponseGetTree{Tree: m.treeEntry}, nil
	}

	buf := make([]byte, 512)
	var entries []*gitapi.TreeEntry
	for k := range m.Blobs {
		_, err := rand.Read(buf)
		if err != nil {
			return nil, err
		}
		h := sha256.Sum256(buf)
		entries = append(entries, &gitapi.TreeEntry{Path: k, Sha: hex.EncodeToString(h[:])})
	}
	m.treeEntry = entries
	return &gitapi.ResponseGetTree{
		Tree: entries,
	}, nil
}

func (m *mockGitClient) GetBlob(ctx context.Context, in *gitapi.RequestGetBlob, opts ...grpc.CallOption) (*gitapi.ResponseGetBlob, error) {
	for _, v := range m.treeEntry {
		if v.Sha == in.Sha {
			return &gitapi.ResponseGetBlob{Content: []byte(m.Blobs[v.Path])}, nil
		}
	}
	return nil, xerrors.Define("not found").WithStack()
}

func (m *mockGitClient) GetFile(ctx context.Context, in *gitapi.RequestGetFile, opts ...grpc.CallOption) (*gitapi.ResponseGetFile, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) ListTag(ctx context.Context, in *gitapi.RequestListTag, opts ...grpc.CallOption) (*gitapi.ResponseListTag, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) ListBranch(ctx context.Context, in *gitapi.RequestListBranch, opts ...grpc.CallOption) (*gitapi.ResponseListBranch, error) {
	//TODO implement me
	panic("implement me")
}

func (m *mockGitClient) Stat(ctx context.Context, in *gitapi.RequestStat, opts ...grpc.CallOption) (*gitapi.ResponseStat, error) {
	// TODO: implement me
	panic("implement me")
}

func (m *mockGitClient) GetRepositoryStatistics(ctx context.Context, in *gitapi.RequestGetRepositoryStatistics, opts ...grpc.CallOption) (*gitapi.ResponseGetRepositoryStatistics, error) {
	//TODO implement me
	panic("implement me")
}

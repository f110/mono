package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"

	"go.f110.dev/mono/go/docutil"
	"go.f110.dev/mono/go/git/api"
)

func TestParsePath(t *testing.T) {
	cases := []struct {
		URL      string
		Repo     string
		FilePath string
	}{
		{
			URL:      "http://example.com/test1/_/docs/README.md",
			Repo:     "test1",
			FilePath: "docs/README.md",
		},
		{
			URL:      "http://example.com/test1/_/docs/README.md",
			Repo:     "test1",
			FilePath: "docs/README.md",
		},
		{
			URL:      "http://example.com/test1/_/docs/README.md",
			Repo:     "test1",
			FilePath: "docs/README.md",
		},
	}

	h, err := newHttpHandler(context.Background(), nil, &stubDocSearchClient{}, "", "", 0)
	require.NoError(t, err)
	for _, tc := range cases {
		t.Run(tc.URL, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, tc.URL, nil)
			repo, filepath := h.parsePath(req)
			assert.Equal(t, tc.Repo, repo)
			assert.Equal(t, tc.FilePath, filepath)
		})
	}
}

func TestServeHTTP(t *testing.T) {
	gitData := &stubGitDataClient{}
	docSearch := &stubDocSearchClient{}
	h, err := newHttpHandler(context.Background(), gitData, docSearch, "repo-doc", "", 0)
	require.NoError(t, err)

	recorder := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "http://example.com/test/_/README.md", nil)
	h.ServeHTTP(recorder, req)

	assert.Contains(t, recorder.Body.String(), "<title>repo-doc - Document title</title>")
	assert.Equal(t, http.StatusOK, recorder.Code)
}

type stubGitDataClient struct{}

var _ gitapi.GitDataClient = &stubGitDataClient{}

func (s *stubGitDataClient) ListRepositories(ctx context.Context, in *gitapi.RequestListRepositories, opts ...grpc.CallOption) (*gitapi.ResponseListRepositories, error) {
	//TODO implement me
	panic("implement me")
}

func (s *stubGitDataClient) ListReferences(ctx context.Context, in *gitapi.RequestListReferences, opts ...grpc.CallOption) (*gitapi.ResponseListReferences, error) {
	//TODO implement me
	panic("implement me")
}

func (s *stubGitDataClient) GetRepository(ctx context.Context, in *gitapi.RequestGetRepository, opts ...grpc.CallOption) (*gitapi.ResponseGetRepository, error) {
	panic("implement me")
}

func (s *stubGitDataClient) GetReference(_ context.Context, in *gitapi.RequestGetReference, opts ...grpc.CallOption) (*gitapi.ResponseGetReference, error) {
	return &gitapi.ResponseGetReference{
		Ref: &gitapi.Reference{
			Name: "master",
			Hash: "012345",
		},
	}, nil
}

func (s *stubGitDataClient) GetCommit(ctx context.Context, in *gitapi.RequestGetCommit, opts ...grpc.CallOption) (*gitapi.ResponseGetCommit, error) {
	return &gitapi.ResponseGetCommit{
		Commit: &gitapi.Commit{
			Author: &gitapi.Signature{},
		},
	}, nil
}

func (s *stubGitDataClient) GetTree(_ context.Context, in *gitapi.RequestGetTree, opts ...grpc.CallOption) (*gitapi.ResponseGetTree, error) {
	return &gitapi.ResponseGetTree{
		Tree: []*gitapi.TreeEntry{
			{Path: "README.md", Sha: "0123456789"},
		},
	}, nil
}

func (s *stubGitDataClient) GetBlob(_ context.Context, in *gitapi.RequestGetBlob, opts ...grpc.CallOption) (*gitapi.ResponseGetBlob, error) {
	return &gitapi.ResponseGetBlob{
		Sha:     "0123456789",
		Content: []byte("# Document title\nHello World!\n"),
		Size:    30,
	}, nil
}

func (s *stubGitDataClient) GetFile(_ context.Context, in *gitapi.RequestGetFile, opts ...grpc.CallOption) (*gitapi.ResponseGetFile, error) {
	return &gitapi.ResponseGetFile{
		Content: []byte("# Document title\nHello World!\n"),
	}, nil
}

func (s *stubGitDataClient) Stat(_ context.Context, in *gitapi.RequestStat, opts ...grpc.CallOption) (*gitapi.ResponseStat, error) {
	return &gitapi.ResponseStat{}, nil
}

func (s *stubGitDataClient) ListTag(ctx context.Context, in *gitapi.RequestListTag, opts ...grpc.CallOption) (*gitapi.ResponseListTag, error) {
	//TODO implement me
	panic("implement me")
}

func (s *stubGitDataClient) ListBranch(ctx context.Context, in *gitapi.RequestListBranch, opts ...grpc.CallOption) (*gitapi.ResponseListBranch, error) {
	//TODO implement me
	panic("implement me")
}

func (s *stubGitDataClient) GetRepositoryStatistics(ctx context.Context, in *gitapi.RequestGetRepositoryStatistics, opts ...grpc.CallOption) (*gitapi.ResponseGetRepositoryStatistics, error) {
	//TODO implement me
	panic("implement me")
}

type stubDocSearchClient struct{}

var _ docutil.DocSearchClient = &stubDocSearchClient{}

func (s *stubDocSearchClient) AvailableFeatures(ctx context.Context, in *docutil.RequestAvailableFeatures, opts ...grpc.CallOption) (*docutil.ResponseAvailableFeatures, error) {
	return &docutil.ResponseAvailableFeatures{PageLink: true, SupportedFileType: []docutil.FileType{docutil.FileType_FILE_TYPE_MARKDOWN}}, nil
}

func (s *stubDocSearchClient) ListRepository(ctx context.Context, in *docutil.RequestListRepository, opts ...grpc.CallOption) (*docutil.ResponseListRepository, error) {
	return &docutil.ResponseListRepository{}, nil
}

func (s *stubDocSearchClient) GetRepository(ctx context.Context, in *docutil.RequestGetRepository, opts ...grpc.CallOption) (*docutil.ResponseGetRepository, error) {
	return &docutil.ResponseGetRepository{
		Repository: &docutil.Repository{Name: "test"},
	}, nil
}

func (s *stubDocSearchClient) GetPage(ctx context.Context, in *docutil.RequestGetPage, opts ...grpc.CallOption) (*docutil.ResponseGetPage, error) {
	return &docutil.ResponseGetPage{
		Doc: "# Document title\nHello World!\n",
	}, nil
}

func (s *stubDocSearchClient) PageLink(ctx context.Context, in *docutil.RequestPageLink, opts ...grpc.CallOption) (*docutil.ResponsePageLink, error) {
	return &docutil.ResponsePageLink{}, nil
}

func (s *stubDocSearchClient) GetDirectory(ctx context.Context, in *docutil.RequestGetDirectory, opts ...grpc.CallOption) (*docutil.ResponseGetDirectory, error) {
	return &docutil.ResponseGetDirectory{}, nil
}

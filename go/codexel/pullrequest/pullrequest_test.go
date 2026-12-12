package pullrequest

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"

	"go.f110.dev/mono/go/codexel/database"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestStore(t *testing.T) {
	ctx := t.Context()
	db, err := database.Open(ctx, filepath.Join(t.TempDir(), "codexel.db"))
	assertion.MustNoError(t, err)
	s := NewStore(db)

	prs, err := s.List(ctx, "/repo")
	assertion.MustNoError(t, err)
	assertion.Len(t, prs, 0)

	err = s.Save(ctx, []*PullRequest{
		{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/1"},
		{Repository: "/repo", ChangeID: "llll", URL: "https://github.com/f110/mono/pull/2"},
		{Repository: "/other", ChangeID: "kkkk", URL: "https://github.com/f110/other/pull/1"},
	})
	assertion.MustNoError(t, err)
	err = s.Save(ctx, []*PullRequest{{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/3"}})
	assertion.MustNoError(t, err)

	prs, err = s.List(ctx, "/repo")
	assertion.MustNoError(t, err)
	assertion.Equal(t, prs, []*PullRequest{
		{Repository: "/repo", ChangeID: "llll", URL: "https://github.com/f110/mono/pull/2"},
		{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/3"},
	})

	err = s.Update(ctx, &PullRequest{Repository: "/repo", ChangeID: "llll", URL: "https://github.com/f110/mono/pull/2", Title: "Fix", State: StateMerged})
	assertion.MustNoError(t, err)
	err = s.Update(ctx, &PullRequest{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/1", Title: "Replaced", State: StateClosed})
	assertion.MustNoError(t, err)
	err = s.Update(ctx, &PullRequest{Repository: "/repo", ChangeID: "mmmm", URL: "https://github.com/f110/mono/pull/4", Title: "Unknown", State: StateOpen})
	assertion.MustNoError(t, err)

	prs, err = s.List(ctx, "")
	assertion.MustNoError(t, err)
	assertion.Equal(t, prs, []*PullRequest{
		{Repository: "/repo", ChangeID: "llll", URL: "https://github.com/f110/mono/pull/2", Title: "Fix", State: StateMerged},
		{Repository: "/other", ChangeID: "kkkk", URL: "https://github.com/f110/other/pull/1"},
		{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/3"},
	})
}

func TestStoreImportFile(t *testing.T) {
	ctx := t.Context()
	db, err := database.Open(ctx, filepath.Join(t.TempDir(), "codexel.db"))
	assertion.MustNoError(t, err)
	s := NewStore(db)
	path := filepath.Join(t.TempDir(), "pullrequests.json")
	assertion.MustNoError(t, os.WriteFile(path, []byte(`{
  "pull_requests": [
    {"repository": "/repo", "change_id": "kkkk", "url": "https://github.com/f110/mono/pull/1"},
    {"repository": "/other", "change_id": "kkkk", "url": "https://github.com/f110/other/pull/1"},
    {"repository": "/repo", "change_id": "llll", "url": "https://github.com/f110/mono/pull/2"}
  ]
}
`), 0644))

	assertion.MustNoError(t, s.ImportFile(ctx, path))
	_, err = os.Stat(path)
	assertion.True(t, errors.Is(err, fs.ErrNotExist))
	prs, err := s.List(ctx, "/repo")
	assertion.MustNoError(t, err)
	assertion.Equal(t, prs, []*PullRequest{
		{Repository: "/repo", ChangeID: "kkkk", URL: "https://github.com/f110/mono/pull/1"},
		{Repository: "/repo", ChangeID: "llll", URL: "https://github.com/f110/mono/pull/2"},
	})

	assertion.MustNoError(t, s.ImportFile(ctx, path))
}

// Package pullrequest provides the record of the pull requests submitted by Codexel.
package pullrequest

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sync"

	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/codexel/database"
	"go.f110.dev/mono/go/codexel/database/dao"
)

// PullRequest is the pull request of the change. Repository is the root of the workspace.
type PullRequest struct {
	Repository string `json:"repository"`
	ChangeID   string `json:"change_id"`
	URL        string `json:"url"`
}

// Store saves the pull requests in the database. The changes are serialized.
type Store struct {
	pullRequests *dao.PullRequest
	mu           sync.Mutex
}

// LegacyPath returns ~/.config/codexel/pullrequests.json which the older versions saved the pull requests in.
func LegacyPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	return filepath.Join(home, ".config", "codexel", "pullrequests.json"), nil
}

func NewStore(db *sql.DB) *Store {
	return &Store{pullRequests: dao.NewPullRequest(db)}
}

// List returns the pull requests of the repository in order of saving.
func (s *Store) List(ctx context.Context, repository string) ([]*PullRequest, error) {
	rows, err := s.pullRequests.ListByRepository(ctx, repository)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	prs := make([]*PullRequest, len(rows))
	for i, v := range rows {
		prs[i] = &PullRequest{Repository: v.Repository, ChangeID: v.ChangeId, URL: v.Url}
	}
	return prs, nil
}

// Save adds the pull requests. The pull request of the same change in the same repository is replaced.
func (s *Store) Save(ctx context.Context, prs []*PullRequest) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	last := make(map[[2]string]int, len(prs))
	existing := make(map[[2]string]int64)
	for i, v := range prs {
		key := [2]string{v.Repository, v.ChangeID}
		last[key] = i
		row, err := s.pullRequests.SelectByRepositoryAndChange(ctx, v.Repository, v.ChangeID)
		switch {
		case errors.Is(err, sql.ErrNoRows):
		case err != nil:
			return xerrors.WithStack(err)
		default:
			existing[key] = row.Id
		}
	}

	err := s.pullRequests.Tx(ctx, func(tx *sql.Tx) error {
		for i, v := range prs {
			key := [2]string{v.Repository, v.ChangeID}
			if last[key] != i {
				continue
			}
			if id, ok := existing[key]; ok {
				if err := s.pullRequests.Delete(ctx, id, dao.WithTx(tx)); err != nil {
					return err
				}
			}
			if _, err := s.pullRequests.Create(ctx, &database.PullRequest{Repository: v.Repository, ChangeId: v.ChangeID, Url: v.URL}, dao.WithTx(tx)); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// ImportFile saves the pull requests in the file of the older versions and removes the file after verifying that the
// pull requests are saved. ImportFile does nothing if the file doesn't exist.
func (s *Store) ImportFile(ctx context.Context, path string) error {
	buf, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return xerrors.WithStack(err)
	}
	var doc struct {
		PullRequests []*PullRequest `json:"pull_requests"`
	}
	if err := json.Unmarshal(buf, &doc); err != nil {
		return xerrors.WithMessagef(err, "failed to parse %s", path)
	}
	if err := s.Save(ctx, doc.PullRequests); err != nil {
		return err
	}

	repositories := make(map[string][]*PullRequest)
	for _, v := range doc.PullRequests {
		repositories[v.Repository] = append(repositories[v.Repository], v)
	}
	for repository, expected := range repositories {
		saved, err := s.List(ctx, repository)
		if err != nil {
			return err
		}
		if !slices.EqualFunc(saved, expected, func(a, b *PullRequest) bool { return *a == *b }) {
			return xerrors.NewfWithStack("the pull requests of %s in %s are not saved correctly", repository, path)
		}
	}
	if err := os.Remove(path); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

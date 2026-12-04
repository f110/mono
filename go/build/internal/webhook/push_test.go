package webhook

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"github.com/google/go-github/v85/github"
	"go.f110.dev/githubmock"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/build/internal/database"
	ghwebhook "go.f110.dev/mono/go/github/webhook"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
)

// pushPayload builds a minimal PushEvent JSON. branch is the short branch
// name (e.g. "master" or "feature"); message is the head_commit message used
// for [skip ci] detection; headSHA is the head_commit id the reconciler reads
// config from (must match the commit the githubmock serves when config is
// fetched).
const opsURL = "https://github.com/f110/ops"

func pushPayload(t *testing.T, branch, message, headSHA string) []byte {
	t.Helper()
	p := map[string]any{
		"ref": "refs/heads/" + branch,
		"head_commit": map[string]any{
			"id":      headSHA,
			"message": message,
		},
		"repository": map[string]any{
			"name":          "ops",
			"full_name":     "f110/ops",
			"html_url":      "https://github.com/f110/ops",
			"clone_url":     "https://github.com/f110/ops.git",
			"master_branch": "master",
			"owner":         map[string]any{"login": "f110"},
		},
	}
	b, err := json.Marshal(p)
	assertion.MustNoError(t, err)
	return b
}

func TestPushReconciler(t *testing.T) {
	logger.SetLogLevel("debug")
	logger.Init()

	cases := []struct {
		name           string
		branch         string
		commitMessage  string
		wantState      ghwebhook.State
		wantSkipReason string
	}{
		{
			name:           "push to a non-main branch is skipped",
			branch:         "feature",
			commitMessage:  "normal commit",
			wantState:      ghwebhook.StateSkipped,
			wantSkipReason: "non-main branch",
		},
		{
			name:           "push to main with [skip ci] is skipped",
			branch:         "master",
			commitMessage:  "[skip ci] no-op change",
			wantState:      ghwebhook.StateSkipped,
			wantSkipReason: "skip ci marker",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d := newTestDAO()
			d.Repository.RegisterListByUrl(opsURL, []*database.SourceRepository{repoFixture(opsURL, "ops")}, nil)
			builder := &recBuilder{}
			r := NewPushReconciler(d.toOptions(), nil, builder, nil, nil)

			ev := &ghwebhook.Event{
				EventType: "push",
				Payload:   pushPayload(t, tc.branch, tc.commitMessage, "deadbeef"),
				State:     ghwebhook.StateProcessing,
				CreatedAt: time.Now(),
			}
			err := reconcile[github.PushEvent](r, ev)
			assertion.MustNoError(t, err)
			assertion.Equal(t, ev.State, tc.wantState)
			assertion.Equal(t, builder.called, false)

			var st PushStatus
			assertion.MustNoError(t, ev.ReadStatus(&st))
			assertion.Equal(t, st.Skipped, true)
			assertion.Equal(t, st.SkipReason, tc.wantSkipReason)
		})
	}
}

// recSyncer records the URLs it was asked to sync so tests can assert that the
// push reconciler triggered a git-data fetch.
type recSyncer struct {
	urls []string
	err  error
}

var _ GitSyncer = (*recSyncer)(nil)

func (s *recSyncer) Sync(_ context.Context, url string) error {
	s.urls = append(s.urls, url)
	return s.err
}

// A push to a non-main branch must still sync git-data before it is skipped
// for dispatch: when the branch backs a pull request, the PR reconciler later
// needs that revision available in git-data-service. The branch is not built
// (state stays SKIPPED with reason "non-main branch"), but the fetch must have
// run.
func TestPushReconciler_SyncsNonMainBranch(t *testing.T) {
	logger.SetLogLevel("debug")
	logger.Init()

	d := newTestDAO()
	d.Repository.RegisterListByUrl(opsURL, []*database.SourceRepository{repoFixture(opsURL, "ops")}, nil)
	builder := &recBuilder{}
	syncer := &recSyncer{}
	r := NewPushReconciler(d.toOptions(), nil, builder, syncer, nil)

	ev := &ghwebhook.Event{
		EventType: "push",
		Payload:   pushPayload(t, "feature", "normal commit", "deadbeef"),
		State:     ghwebhook.StateProcessing,
		CreatedAt: time.Now(),
	}
	err := reconcile[github.PushEvent](r, ev)
	assertion.MustNoError(t, err)

	// git-data was synced for the pushed clone URL even though the branch is
	// not built.
	assertion.MustLen(t, syncer.urls, 1)
	assertion.Equal(t, syncer.urls[0], "https://github.com/f110/ops.git")
	assertion.Equal(t, builder.called, false)
	assertion.Equal(t, ev.State, ghwebhook.StateSkipped)

	var st PushStatus
	assertion.MustNoError(t, ev.ReadStatus(&st))
	assertion.True(t, st.GitSyncedAt != nil)
	assertion.Equal(t, st.SkipReason, "non-main branch")
}

// When a build is dispatched but the builder fails after creating the task
// row, the created task id must still be recorded in the status so the retry
// does not create a duplicate task for the same commit.
func TestPushReconciler_RecordsTasksOnDispatchError(t *testing.T) {
	logger.SetLogLevel("debug")
	logger.Init()

	d := newTestDAO()
	d.Repository.RegisterListByUrl(opsURL, []*database.SourceRepository{repoFixture(opsURL, "ops")}, nil)
	d.Job.RegisterListByRepositoryId(1, nil, nil)
	d.ExternalReleaseTrigger.RegisterListByRepositoryId(1, nil, nil)
	d.ArtifactPublishedRule.RegisterListByRepositoryId(1, nil, nil)
	builder := &recBuilder{err: xerrors.Define("failed to launch job").WithStack()}
	transport, headSHA := configTransport(t, "f110/ops", "push")
	gh := github.NewClient(&http.Client{Transport: transport})
	r := NewPushReconciler(d.toOptions(), gh, builder, nil, nil)

	ev := &ghwebhook.Event{
		Id:        1,
		EventType: "push",
		Payload:   pushPayload(t, "master", "a change", headSHA),
		State:     ghwebhook.StateProcessing,
		CreatedAt: time.Now(),
	}
	err := reconcile[github.PushEvent](r, ev)
	assertion.Error(t, err)
	assertion.Equal(t, ev.State, ghwebhook.StateFailed)

	var st PushStatus
	assertion.MustNoError(t, ev.ReadStatus(&st))
	assertion.Equal(t, len(st.DispatchedTaskIDs), 1)
}

// The rules of on_artifact_published in the default branch are stored even if the repository has no jobs, so
// that the artifact-updater can look them up by the repository of the artifact.
func TestPushReconciler_ReconcilesArtifactPublishedRules(t *testing.T) {
	logger.SetLogLevel("debug")
	logger.Init()

	d := newTestDAO()
	d.Repository.RegisterListByUrl(opsURL, []*database.SourceRepository{repoFixture(opsURL, "ops")}, nil)
	d.Job.RegisterListByRepositoryId(1, nil, nil)
	d.ExternalReleaseTrigger.RegisterListByRepositoryId(1, nil, nil)
	d.ArtifactPublishedRule.RegisterListByRepositoryId(1, []*database.ArtifactPublishedRule{
		{RepositoryId: 1, Name: "old", Artifact: "repo.example.com/old", Configuration: []byte(`{}`)},
		{RepositoryId: 1, Name: "base", Artifact: "repo.example.com/app/manifests", Configuration: []byte(`{}`)},
	}, nil)
	m := githubmock.NewMock()
	commit := githubmock.NewCommit().
		IsHead().
		Files(
			&githubmock.File{Name: ".build/artifact.cue", Body: []byte(`on_artifact_published: {
	base: {
		artifact: "repo.example.com/app/manifests"
		replace: path: "app/base/kustomize.base.yaml"
	}
	server: {
		artifact: "repo.example.com/app/server"
		kustomize_image: path: "app/dev/kustomization.yaml"
	}
}
`)},
			&githubmock.File{Name: ".bazelversion", Body: []byte("8.4.1")},
		)
	assertion.MustNoError(t, m.Repository("f110/ops").Commits(commit))
	builder := &recBuilder{}
	r := NewPushReconciler(d.toOptions(), github.NewClient(&http.Client{Transport: m.Transport()}), builder, nil, nil)

	ev := &ghwebhook.Event{
		Id:        1,
		EventType: "push",
		Payload:   pushPayload(t, "master", "a change", commit.GetSHA()),
		State:     ghwebhook.StateProcessing,
		CreatedAt: time.Now(),
	}
	err := reconcile[github.PushEvent](r, ev)
	assertion.MustNoError(t, err)
	assertion.Equal(t, ev.State, ghwebhook.StateSkipped)
	assertion.Equal(t, builder.called, false)

	var st PushStatus
	assertion.MustNoError(t, ev.ReadStatus(&st))
	assertion.True(t, st.ArtifactPublishedRulesReconciledAt != nil)
	assertion.Equal(t, st.SkipReason, "no build config or no jobs")

	deleted := d.ArtifactPublishedRule.Called("Delete")
	assertion.MustLen(t, deleted, 1)
	assertion.Equal(t, deleted[0].Args["name"], "old")
	updated := d.ArtifactPublishedRule.Called("Update")
	assertion.MustLen(t, updated, 1)
	base := updated[0].Args["artifactPublishedRule"].(*database.ArtifactPublishedRule)
	assertion.Equal(t, base.Name, "base")
	assertion.Equal(t, string(base.Configuration), `{"artifact":"repo.example.com/app/manifests","replace":{"path":"app/base/kustomize.base.yaml"}}`)
	created := d.ArtifactPublishedRule.Called("Create")
	assertion.MustLen(t, created, 1)
	server := created[0].Args["artifactPublishedRule"].(*database.ArtifactPublishedRule)
	assertion.Equal(t, server.RepositoryId, int32(1))
	assertion.Equal(t, server.Name, "server")
	assertion.Equal(t, server.Artifact, "repo.example.com/app/server")
	assertion.Equal(t, string(server.Configuration),
		`{"artifact":"repo.example.com/app/server","kustomize_image":{"path":"app/dev/kustomization.yaml","name":"repo.example.com/app/server"}}`)
}

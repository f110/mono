package webhook

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/google/go-github/v85/github"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/git"
	"go.f110.dev/mono/go/git/api"
	ghwebhook "go.f110.dev/mono/go/github/webhook"
	"go.f110.dev/mono/go/logger"
)

// GitSyncer triggers an immediate fetch of a tracked repository so that a
// pushed revision becomes retrievable through git-data-service. *git.Updater
// implements it; it is declared as an interface so reconcilers can be tested
// without a real repository.
type GitSyncer interface {
	Sync(ctx context.Context, url string) error
}

// PushReconciler handles `push` deliveries. It fetches the build config at
// the pushed revision, reconciles external_release_trigger rows (only for
// main-branch pushes), and dispatches the build tasks for jobs subscribed to
// EventPush.
type PushReconciler struct {
	dao           dao.Options
	githubClient  *github.Client
	builder       Builder
	gitUpdater    GitSyncer
	gitDataClient gitapi.GitDataClient
}

func NewPushReconciler(daos dao.Options, gh *github.Client, builder Builder, gitUpdater GitSyncer, gitDataClient gitapi.GitDataClient) *PushReconciler {
	return &PushReconciler{dao: daos, githubClient: gh, builder: builder, gitUpdater: gitUpdater, gitDataClient: gitDataClient}
}

func (*PushReconciler) EventType() string { return "push" }

func (r *PushReconciler) Reconcile(ctx context.Context, ev *ghwebhook.Event, event *github.PushEvent) error {
	var status PushStatus
	if err := ev.ReadStatus(&status); err != nil {
		return xerrors.WithStack(err)
	}

	repo, err := FindRepository(ctx, r.dao, event.GetRepo().GetHTMLURL())
	if err != nil {
		return err
	}
	if repo == nil {
		status.Skipped = true
		status.SkipReason = "unmanaged repository"
		_ = ev.WriteStatus(&status)
		ev.State = ghwebhook.StateSkipped
		return nil
	}

	if r.gitUpdater != nil && status.GitSyncedAt == nil {
		cloneURL := event.GetRepo().GetCloneURL()
		err := r.gitUpdater.Sync(ctx, cloneURL)
		switch {
		case err == nil:
			status.GitSyncedAt = new(time.Now())
			status.GitSyncError = ""
		case errors.Is(err, git.ErrRepositoryNotTracked):
			status.GitSyncError = "repository is not tracked by git-data-service"
			logger.Log.Info("Skip git sync: repository not tracked", slog.String("repo", cloneURL))
		default:
			status.GitSyncError = err.Error()
			logger.Log.Warn("Failed to sync repository", logger.E(err), slog.String("repo", cloneURL))
			_ = ev.WriteStatus(&status)
			return err
		}
	}

	if status.Skipped {
		ev.State = ghwebhook.StateSkipped
		return nil
	}

	isMain := IsMainBranch(event.GetRef(), event.GetRepo().GetMasterBranch())
	if !isMain {
		// The legacy handler skipped non-main pushes entirely. Preserve that.
		status.Skipped = true
		status.SkipReason = "non-main branch"
		_ = ev.WriteStatus(&status)
		ev.State = ghwebhook.StateSkipped
		return nil
	}
	if SkipCI(event) {
		status.Skipped = true
		status.SkipReason = "skip ci marker"
		_ = ev.WriteStatus(&status)
		ev.State = ghwebhook.StateSkipped
		return nil
	}

	owner := event.GetRepo().GetOwner().GetLogin()
	repoName := event.GetRepo().GetName()
	revision := event.GetHeadCommit().GetID()

	conf, err := r.fetchConfig(ctx, gitDataRepoName(repo), owner, repoName, revision)
	if err != nil {
		return err
	}
	if status.ArtifactPublishedRulesReconciledAt == nil {
		if err := reconcileArtifactPublishedRules(ctx, r.dao, repo, conf.ArtifactPublishedRules); err != nil {
			_ = ev.WriteStatus(&status)
			return err
		}
		status.ArtifactPublishedRulesReconciledAt = new(time.Now())
	}
	if len(conf.Jobs) == 0 {
		// Empty config or no jobs — nothing more to do.
		status.Skipped = true
		status.SkipReason = "no build config or no jobs"
		_ = ev.WriteStatus(&status)
		ev.State = ghwebhook.StateSkipped
		return nil
	}
	if status.ConfigFetchedAt == nil {
		status.ConfigFetchedAt = new(time.Now())
	}

	if status.ExternalReconciledAt == nil {
		if err := reconcileExternalReleaseTriggers(ctx, r.dao, repo, conf.Jobs); err != nil {
			// External release reconcile errors are non-fatal in the legacy
			// flow — they were logged and skipped. Mirror that here so
			// transient DB hiccups don't block the build dispatch.
			logger.Log.Warn("Failed to reconcile external_release triggers", slog.String("repo", repoName), logger.E(err))
		} else {
			status.ExternalReconciledAt = new(time.Now())
		}
	}

	if status.JobsReconciledAt == nil {
		if err := reconcileJobs(ctx, r.dao, repo, conf.Jobs); err != nil {
			// Failing to refresh the manual-job cache is non-fatal: InvokeJob
			// can still fall back to reading from GitHub. Log and continue
			// so a transient DB hiccup doesn't block the build dispatch.
			logger.Log.Warn("Failed to reconcile jobs", slog.String("repo", repoName), logger.E(err))
		} else {
			status.JobsReconciledAt = new(time.Now())
		}
		if repo.BazelVersion != conf.BazelVersion {
			repo.BazelVersion = conf.BazelVersion
			if err := r.dao.Repository.Update(ctx, repo); err != nil {
				logger.Log.Warn("Failed to update bazel_version", slog.String("repo", repoName), logger.E(err))
			}
		}
	}

	if status.DispatchedTaskIDs == nil {
		jobs := conf.Job(config.EventPush)
		tasks, err := dispatchBuilds(ctx, r.builder, owner, repoName, repo, jobs, conf.BazelVersion, revision, "push", true)
		// Checkpoint the created task ids even on a partial failure so a retry
		// resumes instead of dispatching the same jobs again.
		if ids := TaskIDs(tasks); len(ids) > 0 {
			status.DispatchedTaskIDs = ids
		}
		if err != nil {
			_ = ev.WriteStatus(&status)
			return err
		}
	}

	if err := ev.WriteStatus(&status); err != nil {
		return err
	}
	ev.State = ghwebhook.StateSucceeded
	return nil
}

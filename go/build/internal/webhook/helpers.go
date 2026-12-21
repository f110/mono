package webhook

import (
	"context"
	"encoding/json"
	"log/slog"

	"github.com/google/go-github/v85/github"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/logger"
)

// gitDataRepoName returns the key the repository is registered under in
// git-data-service (source_repository.Name). It is resolved from the repository
// URL via FindRepository rather than synthesized from owner/repoName. Returns
// "" for an untracked repository.
func gitDataRepoName(repo *database.SourceRepository) string {
	if repo == nil {
		return ""
	}
	return repo.Name
}

// fetchConfig reads the build configuration for owner/repoName at revision.
// gitDataRepo is the git-data-service key (see gitDataRepoName).
func (r *PushReconciler) fetchConfig(ctx context.Context, gitDataRepo, owner, repoName, revision string) (*config.Config, error) {
	return fetchBuildConfig(ctx, r.githubClient, r.gitDataClient, gitDataRepo, owner, repoName, revision)
}

// fetchBuildConfig reads the build configuration at ref. ref may be a commit
// SHA, "HEAD", or a fully-qualified ref name. When gitDataClient is non-nil,
// the config is read from the git-data-service mirror (keyed by gitDataRepo);
// otherwise it falls back to the GitHub API (keyed by owner/repoName).
func fetchBuildConfig(ctx context.Context, gh *github.Client, gitDataClient gitapi.GitDataClient, gitDataRepo, owner, repoName, ref string) (*config.Config, error) {
	var conf *config.Config
	if gitDataClient != nil {
		c, err := config.ReadFromGitDataService(ctx, gitDataClient, gitDataRepo, owner, repoName, ref)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		conf = c
	} else {
		c, _, err := gh.Repositories.GetCommit(ctx, owner, repoName, ref, nil)
		if err != nil {
			return nil, xerrors.WithMessagef(err, "failed to get the commit: %s", ref)
		}
		sha := c.GetCommit().GetTree().GetSHA()
		c2, err := config.ReadFromSpecifiedCommit(ctx, gh, owner, repoName, sha)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		conf = c2
	}
	return conf, nil
}

// fetchDefaultBranchConfig reads the build configuration from the tip of the
// repository's default branch. Pull requests are built with the base
// (default-branch) configuration rather than the PR head so that untrusted
// contributors cannot alter the build definition through their PR.
//
// git-data-service cannot resolve the symbolic ref "HEAD" — GetTree/GetFile
// look the ref up without dereferencing, so a symbolic ref yields a zero hash
// and the read fails. The default branch is therefore resolved to a concrete
// commit first. The GitHub API resolves "HEAD" to the default branch itself,
// so the fallback path keeps using it.
func fetchDefaultBranchConfig(ctx context.Context, gh *github.Client, gitDataClient gitapi.GitDataClient, gitDataRepo, owner, repoName, defaultBranch string) (*config.Config, error) {
	ref := "HEAD"
	if gitDataClient != nil {
		resp, err := gitDataClient.GetReference(ctx, &gitapi.RequestGetReference{Repo: gitDataRepo, Ref: "refs/heads/" + defaultBranch})
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		ref = resp.GetRef().GetHash()
	}
	return fetchBuildConfig(ctx, gh, gitDataClient, gitDataRepo, owner, repoName, ref)
}

// dispatchBuilds runs the legacy a.build loop: filters jobs to known commands
// and asks the Builder to schedule each one. Returns the tasks the builder
// produced so the caller can checkpoint them.
func dispatchBuilds(ctx context.Context, builder Builder, owner, repoName string, repo *database.SourceRepository, jobs []*config.JobV2, bazelVersion, revision, via string, isMainBranch bool) ([]*database.Task, error) {
	if repo == nil {
		return nil, nil
	}
	var dispatched []*database.Task
	for _, v := range jobs {
		switch v.Command {
		case "build", "test", "run":
		default:
			logger.Log.Warn("Skip creating job", slog.String("command", v.Command))
			continue
		}
		tasks, err := builder.Build(ctx, repo, v, revision, bazelVersion, v.Command, v.Targets, v.Platforms, via, isMainBranch)
		// Build persists the task rows before it may fail to launch the
		// underlying job, so record whatever it created even on error. The
		// caller checkpoints these ids so a retry does not duplicate them.
		dispatched = append(dispatched, tasks...)
		if err != nil {
			return dispatched, xerrors.WithMessagef(err, "failed to start job %s for %s/%s", v.Name, owner, repoName)
		}
	}
	return dispatched, nil
}

// reconcileJobs syncs the `job` table for repo with the manually-triggerable
// jobs in the freshly-parsed config. The `job` table is the cache InvokeJob
// reads from, so non-manual jobs are intentionally excluded. Each row's
// `configuration` column stores the JSON returned by config.MarshalJob so the
// API handler can hydrate a JobV2 without going back to GitHub.
func reconcileJobs(ctx context.Context, daos dao.Options, repo *database.SourceRepository, jobs []*config.JobV2) error {
	want := make(map[string]*config.JobV2)
	for _, j := range jobs {
		if !enumerable.IsInclude(j.Event, config.EventManual) {
			continue
		}
		want[j.Name] = j
	}

	existing, err := daos.Job.ListByRepositoryId(ctx, repo.Id)
	if err != nil {
		return xerrors.WithStack(err)
	}
	existingByName := make(map[string]*database.Job, len(existing))
	for _, e := range existing {
		existingByName[e.Name] = e
	}

	for name, e := range existingByName {
		if _, keep := want[name]; keep {
			continue
		}
		if err := daos.Job.Delete(ctx, e.RepositoryId, e.Name); err != nil {
			return xerrors.WithStack(err)
		}
	}

	for name, j := range want {
		conf, err := config.MarshalJob(j)
		if err != nil {
			return xerrors.WithStack(err)
		}
		if e, ok := existingByName[name]; ok {
			e.Configuration = conf
			if err := daos.Job.Update(ctx, e); err != nil {
				return xerrors.WithStack(err)
			}
		} else {
			if _, err := daos.Job.Create(ctx, &database.Job{
				RepositoryId:  repo.Id,
				Name:          name,
				Configuration: conf,
			}); err != nil {
				return xerrors.WithStack(err)
			}
		}
	}
	return nil
}

// reconcileExternalReleaseTriggers writes the external_release_trigger rows
// for repo to match the external_release jobs in the freshly-parsed config.
// Lifted from api/server.go with no behavioural change; the leader's
// releasewatcher reads these rows on every tick.
func reconcileExternalReleaseTriggers(ctx context.Context, daos dao.Options, repo *database.SourceRepository, jobs []*config.JobV2) error {
	want := make(map[string]*config.JobV2)
	for _, j := range jobs {
		hasEvent := false
		for _, e := range j.Event {
			if e == config.EventExternalRelease {
				hasEvent = true
				break
			}
		}
		if !hasEvent {
			continue
		}
		if j.ExternalSource == nil {
			logger.Log.Warn("external_release job without external_source", slog.String("job", j.Name))
			continue
		}
		want[j.Name] = j
	}

	existing, err := daos.ExternalReleaseTrigger.ListByRepositoryId(ctx, repo.Id)
	if err != nil {
		return xerrors.WithStack(err)
	}
	existingByName := make(map[string]*database.ExternalReleaseTrigger, len(existing))
	for _, e := range existing {
		existingByName[e.JobName] = e
	}

	for name, e := range existingByName {
		if _, keep := want[name]; keep {
			continue
		}
		if err := daos.ExternalReleaseTrigger.Delete(ctx, e.Id); err != nil {
			return xerrors.WithStack(err)
		}
	}

	for name, j := range want {
		src := j.ExternalSource
		kind := src.Kind
		if kind == "" {
			kind = config.ExternalReleaseKindRelease
		}
		if e, ok := existingByName[name]; ok {
			e.Provider = src.Provider
			e.ExternalRepo = src.Repo
			e.Kind = string(kind)
			e.TagPattern = src.TagPattern
			e.IncludePrerelease = src.IncludePrerelease
			if err := daos.ExternalReleaseTrigger.Update(ctx, e); err != nil {
				return xerrors.WithStack(err)
			}
		} else {
			_, err := daos.ExternalReleaseTrigger.Create(ctx, &database.ExternalReleaseTrigger{
				RepositoryId:      repo.Id,
				JobName:           name,
				Provider:          src.Provider,
				ExternalRepo:      src.Repo,
				Kind:              string(kind),
				TagPattern:        src.TagPattern,
				IncludePrerelease: src.IncludePrerelease,
			})
			if err != nil {
				return xerrors.WithStack(err)
			}
		}
	}
	return nil
}

// reconcileArtifactPublishedRules writes the artifact_published_rule rows for repo to match the rules of
// on_artifact_published in the freshly-parsed config.
func reconcileArtifactPublishedRules(ctx context.Context, daos dao.Options, repo *database.SourceRepository, rules []*config.ArtifactPublishedRule) error {
	want := make(map[string]*config.ArtifactPublishedRule, len(rules))
	for _, rule := range rules {
		want[rule.Name] = rule
	}

	existing, err := daos.ArtifactPublishedRule.ListByRepositoryId(ctx, repo.Id)
	if err != nil {
		return xerrors.WithStack(err)
	}
	existingByName := make(map[string]*database.ArtifactPublishedRule, len(existing))
	for _, e := range existing {
		existingByName[e.Name] = e
		if _, keep := want[e.Name]; keep {
			continue
		}
		if err := daos.ArtifactPublishedRule.Delete(ctx, e.RepositoryId, e.Name); err != nil {
			return xerrors.WithStack(err)
		}
	}

	for name, rule := range want {
		conf, err := json.Marshal(rule)
		if err != nil {
			return xerrors.WithStack(err)
		}
		if e, ok := existingByName[name]; ok {
			e.Artifact = rule.Artifact
			e.Configuration = conf
			if err := daos.ArtifactPublishedRule.Update(ctx, e); err != nil {
				return xerrors.WithStack(err)
			}
			continue
		}
		_, err = daos.ArtifactPublishedRule.Create(ctx, &database.ArtifactPublishedRule{
			RepositoryId:  repo.Id,
			Name:          name,
			Artifact:      rule.Artifact,
			Configuration: conf,
		})
		if err != nil {
			return xerrors.WithStack(err)
		}
	}
	return nil
}

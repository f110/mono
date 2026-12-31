package apiserver

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/Masterminds/semver/v3"
	"github.com/google/go-github/v85/github"
	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/timestamppb"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/build/internal/version"
	"go.f110.dev/mono/go/build/model"
	"go.f110.dev/mono/go/collections/set"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/storage"
)

type apiService struct {
	builder                Builder
	dao                    dao.Options
	githubClient           *github.Client
	gitDataClient          gitapi.GitDataClient
	gitCloner              GitCloner
	stClient               *storage.S3
	logStorage             LogStorage
	bazelMirrorPrefix      string
	serverConfig           *api.ServerConfig
	artifactRegistry       ArtifactRegistry
	artifactEventPublisher ArtifactEventPublisher
}

// maxArtifactSize caps the total bytes accepted for a single artifact upload.
const maxArtifactSize = 2 << 30 // 2 GiB

var commitHashRegexp = regexp.MustCompile(`^[0-9a-f]{40}$`)

var _ api.APIServer = (*apiService)(nil)

func newAPIService(builder Builder, dao dao.Options, githubClient *github.Client, gitDataClient gitapi.GitDataClient, gitCloner GitCloner, stClient, logStorage *storage.S3, bazelMirrorPrefix string, serverConfig *api.ServerConfig, artifactRegistry ArtifactRegistry, artifactEventPublisher ArtifactEventPublisher) *apiService {
	return &apiService{builder: builder, dao: dao, githubClient: githubClient, gitDataClient: gitDataClient, gitCloner: gitCloner, stClient: stClient, logStorage: logStorage, bazelMirrorPrefix: bazelMirrorPrefix, serverConfig: serverConfig, artifactRegistry: artifactRegistry, artifactEventPublisher: artifactEventPublisher}
}

func (s *apiService) ListRepositories(ctx context.Context, req *api.RequestListRepositories) (*api.ResponseListRepositories, error) {
	var allRepo []*database.SourceRepository
	var err error
	if len(req.GetIds()) > 0 {
		if len(req.GetIds()) > 100 {
			return nil, status.Error(codes.InvalidArgument, "too many ids specified")
		}
		allRepo, err = s.dao.Repository.SelectMulti(ctx, req.GetIds()...)
	} else {
		allRepo, err = s.dao.Repository.ListAll(ctx)
	}
	if err != nil {
		logger.Log.Warn("Failed to list repositories", logger.E(err))
		return nil, status.Error(codes.Internal, "Failed to list repositories")
	}
	repositories := enumerable.Map(allRepo, s.dbRepoToAPIRepo)
	if s.gitDataClient != nil {
		for i, repo := range allRepo {
			if repo.DefaultBranch == "" {
				continue
			}
			resp, err := s.gitDataClient.GetReference(ctx, &gitapi.RequestGetReference{Repo: repo.Name, Ref: "refs/heads/" + repo.DefaultBranch})
			if err != nil {
				logger.Log.Warn("Failed to get HEAD revision from git-data-service", logger.E(err), slog.String("repo", repo.Name))
				continue
			}
			repositories[i].SetHeadRevision(resp.GetRef().GetHash())
		}
	}
	return api.ResponseListRepositories_builder{Repositories: repositories}.Build(), nil
}

func (s *apiService) ListTasks(ctx context.Context, req *api.RequestListTasks) (*api.ResponseListTasks, error) {
	// TODO: Implement pagination
	if len(req.GetIds()) > 0 {
		if len(req.GetIds()) > 100 {
			return nil, status.Error(codes.InvalidArgument, "too many ids specified")
		}
		t, err := s.dao.Task.SelectMulti(ctx, req.GetIds()...)
		if err != nil {
			return nil, status.Error(codes.Internal, "Failed to list tasks")
		}
		var tasks []*model.Task
		tasks = enumerable.Map(t, s.dbTaskToAPITaskWithTestReport(ctx))
		return api.ResponseListTasks_builder{Tasks: tasks}.Build(), nil
	} else if len(req.GetRevisions()) > 0 {
		if len(req.GetRepositoryIds()) == 0 {
			return nil, status.Error(codes.InvalidArgument, "repository_ids must be specified with revisions")
		}
		if len(req.GetRepositoryIds())*len(req.GetRevisions()) > 100 {
			return nil, status.Error(codes.InvalidArgument, "too many repository_ids and revisions specified")
		}
		var allTasks []*model.Task
		for _, repoId := range req.GetRepositoryIds() {
			for _, rev := range req.GetRevisions() {
				t, err := s.dao.Task.ListByRevision(ctx, repoId, rev, dao.Sort("id"))
				if err != nil {
					logger.Log.Warn("Failed to list tasks by revision", logger.E(err), slog.String("revision", rev))
					return nil, status.Error(codes.Internal, "Failed to list tasks")
				}
				allTasks = append(allTasks, enumerable.Map(t, s.dbTaskToAPITaskWithTestReport(ctx))...)
			}
		}
		return api.ResponseListTasks_builder{Tasks: allTasks}.Build(), nil
	} else if len(req.GetRepositoryIds()) > 0 {
		var allTasks []*model.Task
		for _, v := range req.GetRepositoryIds() {
			t, err := s.dao.Task.ListByRepositoryId(ctx, v, dao.Sort("id"), dao.Desc)
			if err != nil {
				return nil, status.Error(codes.Internal, "Failed to list tasks")
			}
			tasks := enumerable.Map(t, s.dbTaskToAPITaskWithTestReport(ctx))
			allTasks = append(allTasks, tasks...)
		}
		return api.ResponseListTasks_builder{Tasks: allTasks}.Build(), nil
	}

	// We don't return test reports when requested all tasks.
	pageSize := 100
	if req.HasPageSize() {
		pageSize = int(req.GetPageSize())
	}
	if pageSize > 100 {
		pageSize = 100
	}
	var receivedTasks []*database.Task
	if req.HasPageToken() {
		boundary, err := strconv.Atoi(req.GetPageToken())
		if err != nil {
			return nil, status.Error(codes.InvalidArgument, "invalid page_token")
		}
		t, err := s.dao.Task.ListOffsetAll(ctx, int32(boundary), dao.Limit(pageSize+1), dao.Sort("id"), dao.Desc)
		if err != nil {
			logger.Log.Warn("Failed to list all tasks", logger.E(err))
			return nil, status.Error(codes.Internal, "failed to list all tasks")
		}
		receivedTasks = t
	} else {
		t, err := s.dao.Task.ListAll(ctx, dao.Desc, dao.Limit(pageSize+1), dao.Desc)
		if err != nil {
			logger.Log.Warn("Failed to list all tasks", logger.E(err))
			return nil, status.Error(codes.Internal, "failed to list all tasks")
		}
		receivedTasks = t
	}
	var nextPageToken *string
	if len(receivedTasks) == pageSize+1 {
		nextPageToken = new(fmt.Sprintf("%d", receivedTasks[pageSize].Id))
		receivedTasks = receivedTasks[:pageSize]
	}
	return api.ResponseListTasks_builder{
		Tasks:         enumerable.Map(receivedTasks, s.dbTaskToAPITask),
		NextPageToken: nextPageToken,
	}.Build(), nil
}

func (s *apiService) SaveRepository(ctx context.Context, req *api.RequestSaveRepository) (*api.ResponseSaveRepository, error) {
	if !req.HasRepository() {
		return nil, status.Error(codes.InvalidArgument, "no repository specified")
	}
	if req.GetRepository().HasId() {
		return nil, status.Error(codes.InvalidArgument, "mutating the repository is not supported yet")
	}

	repo, err := s.dao.Repository.Create(ctx, &database.SourceRepository{
		Name:     req.GetRepository().GetName(),
		Url:      req.GetRepository().GetUrl(),
		CloneUrl: req.GetRepository().GetCloneUrl(),
		Private:  req.GetRepository().GetPrivate(),
	})
	if err != nil {
		logger.Log.Error("Failed to create repository", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to save repository")
	}
	if s.gitCloner != nil {
		if err := s.gitCloner.Clone(ctx, repo.CloneUrl); err != nil {
			logger.Log.Warn("Failed to request the clone of the repository", logger.E(err), slog.String("url", repo.CloneUrl))
		}
	}
	return api.ResponseSaveRepository_builder{Repository: s.dbRepoToAPIRepo(repo)}.Build(), nil
}

func (s *apiService) DeleteRepository(ctx context.Context, req *api.RequestDeleteRepository) (*api.ResponseDeleteRepository, error) {
	if err := s.dao.Repository.Delete(ctx, req.GetRepositoryId()); err != nil {
		return nil, status.Error(codes.Internal, "failed to delete repository")
	}
	return api.ResponseDeleteRepository_builder{}.Build(), nil
}

func (s *apiService) ListJobs(ctx context.Context, req *api.RequestListJobs) (*api.ResponseListJobs, error) {
	j, err := s.dao.Job.ListByRepositoryId(ctx, req.GetRepositoryId())
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to list jobs")
	}
	jobs := enumerable.Map(j, dbJobToAPIJob)
	return api.ResponseListJobs_builder{Jobs: jobs}.Build(), nil
}

func (s *apiService) InvokeJob(ctx context.Context, req *api.RequestInvokeJob) (*api.ResponseInvokeJob, error) {
	if req.HasTaskId() {
		task, err := s.dao.Task.Select(ctx, req.GetTaskId())
		if err != nil {
			logger.Log.Info("Task is not found", logger.E(err))
			return nil, status.Error(codes.NotFound, "Task not found")
		}
		u, err := url.Parse(task.Repository.Url)
		if err != nil {
			return nil, status.Error(codes.Internal, "failed to parse repository url")
		}
		p := strings.Split(u.Path, "/")
		owner, repoName := p[1], p[2]

		jobConfiguration := &config.JobV2{}
		if task.JobConfiguration != nil && len(*task.JobConfiguration) > 0 {
			j := &config.Job{}
			if err := config.UnmarshalJob([]byte(*task.JobConfiguration), j); err != nil {
				if err := config.UnmarshalJobV2([]byte(*task.JobConfiguration), jobConfiguration, owner, repoName); err != nil {
					return nil, status.Error(codes.FailedPrecondition, err.Error())
				}
			} else {
				jobConfiguration = j.ToV2()
			}
		} else if len(task.ParsedJobConfiguration) > 0 {
			j := &config.Job{}
			if err := config.UnmarshalJob(task.ParsedJobConfiguration, j); err != nil {
				if err := config.UnmarshalJobV2(task.ParsedJobConfiguration, jobConfiguration, owner, repoName); err != nil {
					return nil, status.Error(codes.FailedPrecondition, err.Error())
				}
			} else {
				jobConfiguration = j.ToV2()
			}
		}
		newTasks, err := s.builder.Build(
			ctx,
			task.Repository,
			jobConfiguration,
			task.Revision,
			task.BazelVersion,
			task.Command,
			jobConfiguration.Targets,
			jobConfiguration.Platforms,
			"api",
			task.IsTrunk,
		)
		if err != nil {
			logger.Log.Warn("Failed build job", logger.E(err))
			return nil, status.Error(codes.Internal, "Failed to build job")
		}

		logger.Log.Info("Success enqueue redo-job", slog.Int("task_id", int(task.Id)), slog.Int("new_task_id", int(newTasks[len(newTasks)-1].Id)))
		return api.ResponseInvokeJob_builder{TaskId: new(newTasks[len(newTasks)-1].Id)}.Build(), nil
	}

	if !req.HasRepositoryId() || !req.HasJobName() {
		return nil, status.Error(codes.InvalidArgument, "no repository or job name specified")
	}

	repo, err := s.dao.Repository.Select(ctx, req.GetRepositoryId())
	if err != nil {
		return nil, status.Error(codes.NotFound, "repository not found")
	}
	u, err := url.Parse(repo.Url)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to parse repository url")
	}
	p := strings.Split(u.Path, "/")
	owner, repoName := p[1], p[2]
	jobRow, err := s.dao.Job.Select(ctx, repo.Id, req.GetJobName())
	if err != nil {
		return nil, status.Error(codes.NotFound, "job not found")
	}
	if len(jobRow.Configuration) == 0 {
		return nil, status.Error(codes.FailedPrecondition, "job configuration is not cached yet")
	}
	job := &config.JobV2{}
	if err := config.UnmarshalJobV2(jobRow.Configuration, job, owner, repoName); err != nil {
		return nil, status.Error(codes.Internal, "failed to decode job configuration")
	}
	job, err = job.WithParams(req.GetParams())
	if err != nil {
		return nil, status.Error(codes.InvalidArgument, err.Error())
	}
	revision, bazelVersion := req.GetRevision(), repo.BazelVersion
	if revision == "" {
		revision, err = s.resolveDefaultBranchRevision(ctx, owner, repoName, repo.DefaultBranch)
		if err != nil {
			logger.Log.Warn("Failed to resolve default branch revision", logger.E(err), slog.String("owner", owner), slog.String("repo", repoName), slog.String("branch", repo.DefaultBranch))
			return nil, status.Error(codes.Internal, "failed to resolve default branch revision")
		}
	} else {
		if !commitHashRegexp.MatchString(revision) {
			return nil, status.Error(codes.InvalidArgument, "revision must be the full commit hash")
		}
		found, err := s.commitExists(ctx, repo.Name, owner, repoName, revision)
		if err != nil {
			logger.Log.Warn("Failed to get the commit", logger.E(err), slog.String("owner", owner), slog.String("repo", repoName), slog.String("revision", revision))
			return nil, status.Error(codes.Internal, "failed to get the commit")
		}
		if !found {
			return nil, status.Error(codes.NotFound, "commit not found")
		}
		bazelVersion, err = s.readBazelVersion(ctx, repo.Name, owner, repoName, revision)
		if err != nil {
			logger.Log.Warn("Failed to read the version of Bazel", logger.E(err), slog.String("owner", owner), slog.String("repo", repoName), slog.String("revision", revision))
			return nil, status.Error(codes.Internal, "failed to read the version of Bazel")
		}
	}
	newTasks, err := s.builder.Build(
		ctx,
		repo,
		job,
		revision,
		bazelVersion,
		job.Command,
		job.Targets,
		job.Platforms,
		"manual",
		false,
	)
	if err != nil {
		logger.Log.Warn("Failed to invoke job", logger.E(err), slog.String("owner", owner), slog.String("repo", repoName), slog.String("job_name", job.Name))
		return nil, status.Error(codes.Internal, "failed to invoke job")
	}
	if newTasks == nil {
		logger.Log.Warn("Failed to invoke job without error", slog.String("owner", owner), slog.String("repo", repoName), slog.String("job_name", job.Name))
		return nil, status.Error(codes.Internal, "failed to invoke job")
	}

	return api.ResponseInvokeJob_builder{TaskId: new(newTasks[0].Id)}.Build(), nil
}

// resolveDefaultBranchRevision returns the commit SHA at the tip of branch.
// Prefers git-data-service when configured, otherwise falls back to the
// GitHub API.
func (s *apiService) resolveDefaultBranchRevision(ctx context.Context, owner, repoName, branch string) (string, error) {
	if s.gitDataClient != nil {
		resp, err := s.gitDataClient.GetReference(ctx, &gitapi.RequestGetReference{Repo: repoName, Ref: "refs/heads/" + branch})
		if err != nil {
			return "", err
		}
		return resp.GetRef().GetHash(), nil
	}
	c, _, err := s.githubClient.Repositories.GetCommit(ctx, owner, repoName, branch, nil)
	if err != nil {
		return "", err
	}
	return c.GetSHA(), nil
}

// commitExists reports whether revision, which is the full commit hash, is the commit in the repository.
// gitDataRepo is the name of the repository in git-data-service.
func (s *apiService) commitExists(ctx context.Context, gitDataRepo, owner, repoName, revision string) (bool, error) {
	if s.gitDataClient != nil {
		_, err := s.gitDataClient.GetCommit(ctx, &gitapi.RequestGetCommit{Repo: gitDataRepo, Sha: revision})
		if status.Code(err) == codes.NotFound {
			return false, nil
		}
		if err != nil {
			return false, xerrors.WithStack(err)
		}
		return true, nil
	}
	_, res, err := s.githubClient.Repositories.GetCommit(ctx, owner, repoName, revision, nil)
	// GitHub returns 422 if the hash is well-formed but the commit doesn't exist.
	if res != nil && (res.StatusCode == http.StatusNotFound || res.StatusCode == http.StatusUnprocessableEntity) {
		return false, nil
	}
	if err != nil {
		return false, xerrors.WithStack(err)
	}
	return true, nil
}

// readBazelVersion returns the version of Bazel which the source tree of revision requires.
// gitDataRepo is the name of the repository in git-data-service.
func (s *apiService) readBazelVersion(ctx context.Context, gitDataRepo, owner, repoName, revision string) (string, error) {
	if s.gitDataClient != nil {
		return config.ReadBazelVersionFromGitDataService(ctx, s.gitDataClient, gitDataRepo, revision)
	}
	return config.ReadBazelVersionFromSpecifiedCommit(ctx, s.githubClient, owner, repoName, revision)
}

func (s *apiService) ForceStopTask(ctx context.Context, req *api.RequestForceStopTask) (*api.ResponseForceStopTask, error) {
	if err := s.builder.ForceStop(ctx, req.GetTaskId()); err != nil {
		return nil, status.Error(codes.Internal, "failed to force stop task")
	}
	return api.ResponseForceStopTask_builder{}.Build(), nil
}

func (s *apiService) CompleteTask(ctx context.Context, req *api.RequestCompleteTask) (*api.ResponseCompleteTask, error) {
	if s.serverConfig == nil || !s.serverConfig.GetEmulateJobControl() {
		return nil, status.Error(codes.FailedPrecondition, "emulate job control is disabled")
	}
	if err := s.builder.CompleteTask(ctx, req.GetTaskId(), req.GetSuccess()); err != nil {
		logger.Log.Warn("Failed to complete task in emulation", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to complete task")
	}
	return api.ResponseCompleteTask_builder{}.Build(), nil
}

func (s *apiService) GetServerInfo(ctx context.Context, _ *api.RequestGetServerInfo) (*api.ResponseGetServerInfo, error) {
	objs, err := s.stClient.List(ctx, s.bazelMirrorPrefix)
	if err != nil {
		logger.Log.Warn("Failed to list bazel mirror objects", logger.E(err))
	}
	var versions semver.Collection
	for _, v := range objs {
		name := filepath.Base(v.Name)
		if !strings.HasPrefix(name, "bazel-") {
			continue
		}
		ver := name[6:]
		if idx := strings.Index(ver, "-"); idx >= 0 {
			ver = ver[:idx]
		}
		if sv, err := semver.NewVersion(ver); err == nil {
			versions = append(versions, sv)
		}
	}
	versions = enumerable.Uniq(versions, func(t *semver.Version) string { return t.String() })
	sort.Sort(versions)
	versionStrings := enumerable.Map(versions, func(t *semver.Version) string { return t.String() })
	schemaVersion := database.SchemaHash
	res := api.ResponseGetServerInfo_builder{SupportedBazelVersions: versionStrings, SchemaVersion: &schemaVersion, Config: s.serverConfig, CommitSha: new(version.CommitSha)}.Build()
	if t := version.CommitTimestamp(); !t.IsZero() {
		res.SetCommitTime(timestamppb.New(t))
	}
	return res, nil
}

func (s *apiService) ListExternalReleaseTriggers(ctx context.Context, req *api.RequestListExternalReleaseTriggers) (*api.ResponseListExternalReleaseTriggers, error) {
	var rows []*database.ExternalReleaseTrigger
	var err error
	if req.GetRepositoryId() > 0 {
		rows, err = s.dao.ExternalReleaseTrigger.ListByRepositoryId(ctx, req.GetRepositoryId())
	} else {
		rows, err = s.dao.ExternalReleaseTrigger.ListAll(ctx)
	}
	if err != nil {
		logger.Log.Warn("Failed to list external_release_trigger", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to list external_release_trigger")
	}

	repoCache := make(map[int32]*database.SourceRepository)
	triggers := make([]*model.ExternalReleaseTrigger, 0, len(rows))
	for _, r := range rows {
		repo, ok := repoCache[r.RepositoryId]
		if !ok {
			sr, err := s.dao.Repository.Select(ctx, r.RepositoryId)
			if err != nil {
				logger.Log.Warn("Failed to load source_repository for trigger", logger.E(err))
				continue
			}
			repoCache[r.RepositoryId] = sr
			repo = sr
		}
		externalURL := externalRepoURL(r.Provider, r.ExternalRepo)
		triggers = append(triggers, model.ExternalReleaseTrigger_builder{
			Id:                new(r.Id),
			RepositoryId:      new(r.RepositoryId),
			RepositoryName:    new(repo.Name),
			RepositoryUrl:     new(repo.Url),
			JobName:           new(r.JobName),
			Provider:          new(r.Provider),
			ExternalRepo:      new(r.ExternalRepo),
			ExternalRepoUrl:   new(externalURL),
			Kind:              new(r.Kind),
			TagPattern:        new(r.TagPattern),
			IncludePrerelease: new(r.IncludePrerelease),
		}.Build())
	}
	return api.ResponseListExternalReleaseTriggers_builder{Triggers: triggers}.Build(), nil
}

func (s *apiService) ListGithubEvents(ctx context.Context, req *api.RequestListGithubEvents) (*api.ResponseListGithubEvents, error) {
	if req.HasEventId() {
		row, err := s.dao.GithubEvent.Select(ctx, req.GetEventId())
		if err != nil {
			logger.Log.Info("github_event is not found", logger.E(err))
			return nil, status.Error(codes.NotFound, "github_event not found")
		}
		return api.ResponseListGithubEvents_builder{Events: []*model.GithubEvent{dbGithubEventToModel(row)}}.Build(), nil
	}

	rows, err := s.dao.GithubEvent.ListAll(ctx, dao.Sort("id"), dao.Desc)
	if err != nil {
		logger.Log.Warn("Failed to list github_event", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to list github_event")
	}

	events := make([]*model.GithubEvent, 0, len(rows))
	for _, r := range rows {
		events = append(events, dbGithubEventToModel(r))
	}
	return api.ResponseListGithubEvents_builder{Events: events}.Build(), nil
}

// dbGithubEventToModel projects the on-disk row into the wire format the
// dashboard consumes. The proto enum name (e.g. "PENDING") is more useful
// than the integer to a human reader, and status is sent as a raw JSON
// string since its schema varies by event_type.
func dbGithubEventToModel(r *database.GithubEvent) *model.GithubEvent {
	repo, repoURL := extractRepositoryFromPayload(r.Payload)
	b := model.GithubEvent_builder{
		Id:            new(r.Id),
		DeliveryId:    new(r.DeliveryId),
		EventType:     new(r.EventType),
		Action:        new(r.Action),
		State:         new(githubEventStateName(r.State)),
		Status:        new(string(r.Status)),
		LastError:     new(r.LastError),
		CreatedAt:     timestamppb.New(r.CreatedAt),
		Repository:    &repo,
		RepositoryUrl: &repoURL,
	}
	if r.UpdatedAt != nil {
		b.UpdatedAt = timestamppb.New(*r.UpdatedAt)
	}
	return b.Build()
}

// extractRepositoryFromPayload pulls repository.full_name / html_url out of a
// GitHub webhook payload. Every GitHub event payload includes a `repository`
// object, so this works uniformly across event_type. Returns empty strings on
// any parse failure so the API row is still renderable.
func extractRepositoryFromPayload(payload []byte) (name, htmlURL string) {
	if len(payload) == 0 {
		return "", ""
	}
	var p struct {
		Repository struct {
			FullName string `json:"full_name"`
			HTMLURL  string `json:"html_url"`
		} `json:"repository"`
	}
	if err := json.Unmarshal(payload, &p); err != nil {
		return "", ""
	}
	return p.Repository.FullName, p.Repository.HTMLURL
}

func githubEventStateName(s database.GithubEventState) string {
	switch s {
	case database.GithubEventStatePending:
		return "PENDING"
	case database.GithubEventStateProcessing:
		return "PROCESSING"
	case database.GithubEventStateSucceeded:
		return "SUCCEEDED"
	case database.GithubEventStateFailed:
		return "FAILED"
	case database.GithubEventStateExpired:
		return "EXPIRED"
	case database.GithubEventStateSkipped:
		return "SKIPPED"
	default:
		return fmt.Sprintf("UNKNOWN(%d)", s)
	}
}

func externalRepoURL(provider, repo string) string {
	switch provider {
	case "github":
		return "https://github.com/" + repo
	default:
		return ""
	}
}

func (*apiService) dbTaskToAPITask(task *database.Task) *model.Task {
	var startAt, finishedAt *timestamppb.Timestamp
	if task.StartAt != nil {
		startAt = timestamppb.New(*task.StartAt)
	}
	if task.FinishedAt != nil {
		finishedAt = timestamppb.New(*task.FinishedAt)
	}
	var cpuLimit, memoryLimit string
	if task.JobConfiguration != nil && len(*task.JobConfiguration) > 0 {
		jobConf := &config.Job{}
		if err := config.UnmarshalJob([]byte(*task.JobConfiguration), jobConf); err == nil {
			cpuLimit = jobConf.CPULimit
			memoryLimit = jobConf.MemoryLimit
		}
	} else if len(task.ParsedJobConfiguration) > 0 {
		jobConf := &config.Job{}
		if err := config.UnmarshalJob(task.ParsedJobConfiguration, jobConf); err == nil {
			cpuLimit = jobConf.CPULimit
			memoryLimit = jobConf.MemoryLimit
		} else {
			j := &config.JobV2{}
			if err := config.UnmarshalJobV2(task.ParsedJobConfiguration, j, "", ""); err == nil {
				cpuLimit = j.CPULimit
				memoryLimit = j.MemoryLimit
			}
		}
	}
	return model.Task_builder{
		Id:                  new(task.Id),
		RepositoryId:        new(task.RepositoryId),
		JobName:             new(task.JobName),
		Revision:            new(task.Revision),
		BazelVersion:        new(task.BazelVersion),
		Command:             new(task.Command),
		IsTrunk:             new(task.IsTrunk),
		Success:             new(task.Success),
		LogFile:             new(task.LogFile),
		Targets:             strings.Split(task.Targets, ","),
		Platform:            new(task.Platform),
		Via:                 new(task.Via),
		ConfigName:          new(task.ConfigName),
		Node:                new(task.Node),
		Manifest:            new(task.Manifest),
		Container:           new(task.Container),
		CpuLimit:            new(cpuLimit),
		MemoryLimit:         new(memoryLimit),
		ExecutedTestsCount:  new(task.ExecutedTestsCount),
		SucceededTestsCount: new(task.SucceededTestsCount),
		StartAt:             startAt,
		FinishedAt:          finishedAt,
		CreatedAt:           timestamppb.New(task.CreatedAt),
		UpdatedAt:           timestamppb.New(task.CreatedAt),
	}.Build()
}

func (s *apiService) dbTaskToAPITaskWithTestReport(ctx context.Context) func(v *database.Task) *model.Task {
	return func(v *database.Task) *model.Task {
		task := s.dbTaskToAPITask(v)
		tr, err := s.dao.TestReport.ListByTaskId(ctx, task.GetId())
		if err != nil {
			logger.Log.Warn("Failed to get test report by task id", slog.Int("task_id", int(task.GetId())))
			return task
		}
		testReports := enumerable.Map(tr, s.dbTestReportToAPITestReport)
		task.SetTestReports(testReports)

		bm, err := s.dao.BuildMetrics.ListByTaskId(ctx, task.GetId())
		if err != nil {
			logger.Log.Warn("Failed to get build metrics by task id", slog.Int("task_id", int(task.GetId())))
			return task
		}
		if len(bm) > 0 {
			task.SetBuildMetrics(dbBuildMetricsToAPIBuildMetrics(bm[0]))
		}
		return task
	}
}

func (*apiService) dbTestReportToAPITestReport(tr *database.TestReport) *model.TestReport {
	return model.TestReport_builder{
		Label:    new(tr.Label),
		Status:   new(model.TestStatus(tr.Status)),
		Duration: new(tr.Duration),
	}.Build()
}

func dbBuildMetricsToAPIBuildMetrics(m *database.BuildMetrics) *model.BuildMetrics {
	return model.BuildMetrics_builder{
		RemoteCacheHits:               new(m.RemoteCacheHits),
		WallTimeMs:                    new(m.WallTimeMs),
		CpuTimeMs:                     new(m.CpuTimeMs),
		AnalysisPhaseTimeMs:           new(m.AnalysisPhaseTimeMs),
		ExecutionPhaseTimeMs:          new(m.ExecutionPhaseTimeMs),
		ActionsCreated:                new(m.ActionsCreated),
		ActionsExecuted:               new(m.ActionsExecuted),
		GraphActionCount:              new(m.GraphActionCount),
		OutputArtifactCount:           new(m.OutputArtifactCount),
		SkyframeNodeCount:             new(m.SkyframeNodeCount),
		TargetsConfigured:             new(m.TargetsConfigured),
		PackagesLoaded:                new(m.PackagesLoaded),
		SourceArtifactsReadBytes:      new(m.SourceArtifactsReadBytes),
		SourceArtifactsReadCount:      new(m.SourceArtifactsReadCount),
		OutputArtifactsSeenBytes:      new(m.OutputArtifactsSeenBytes),
		OutputArtifactsSeenCount:      new(m.OutputArtifactsSeenCount),
		OutputArtifactsFromCacheBytes: new(m.OutputArtifactsFromCacheBytes),
		OutputArtifactsFromCacheCount: new(m.OutputArtifactsFromCacheCount),
	}.Build()
}

func (*apiService) dbRepoToAPIRepo(repo *database.SourceRepository) *model.Repository {
	return model.Repository_builder{
		Id:       new(repo.Id),
		Name:     new(repo.Name),
		Url:      new(repo.Url),
		CloneUrl: new(repo.CloneUrl),
		Private:  new(repo.Private),
	}.Build()
}

func dbJobToAPIJob(job *database.Job) *model.Job {
	var params []*model.JobParam
	if len(job.Configuration) > 0 {
		conf := &config.JobV2{}
		if err := config.UnmarshalJobV2(job.Configuration, conf, "", ""); err != nil {
			logger.Log.Warn("Failed to decode job configuration", logger.E(err), slog.String("job_name", job.Name))
		}
		for _, name := range slices.Sorted(maps.Keys(conf.Params)) {
			params = append(params, model.JobParam_builder{
				Name:        new(name),
				Description: new(conf.Params[name].Description),
				Required:    new(conf.Params[name].Required),
			}.Build())
		}
	}
	return model.Job_builder{
		Name:         new(job.Name),
		RepositoryId: new(job.RepositoryId),
		Params:       params,
	}.Build()
}

// ListArtifacts returns the artifacts recorded for a single task (task_id), or
// aggregated over a commit's tasks (repository_id + revision). A commit can be
// built by several tasks (platforms/jobs), so the commit form unions them.
func (s *apiService) ListArtifacts(ctx context.Context, req *api.RequestListArtifacts) (*api.ResponseListArtifacts, error) {
	if req.GetTaskId() > 0 {
		rows, err := s.dao.Artifact.ListByTaskId(ctx, req.GetTaskId(), dao.Sort("id"))
		if err != nil {
			logger.Log.Warn("Failed to list artifacts by task", logger.E(err), slog.Int("task_id", int(req.GetTaskId())))
			return nil, status.Error(codes.Internal, "failed to list artifacts")
		}
		return api.ResponseListArtifacts_builder{Artifacts: enumerable.Map(rows, dbArtifactToAPIArtifact)}.Build(), nil
	}
	if req.GetRepositoryId() > 0 && req.GetRevision() != "" {
		tasks, err := s.dao.Task.ListByRevision(ctx, req.GetRepositoryId(), req.GetRevision(), dao.Sort("id"))
		if err != nil {
			logger.Log.Warn("Failed to list tasks by revision", logger.E(err), slog.String("revision", req.GetRevision()))
			return nil, status.Error(codes.Internal, "failed to list artifacts")
		}
		var artifacts []*model.Artifact
		for _, t := range tasks {
			rows, err := s.dao.Artifact.ListByTaskId(ctx, t.Id, dao.Sort("id"))
			if err != nil {
				logger.Log.Warn("Failed to list artifacts by task", logger.E(err), slog.Int("task_id", int(t.Id)))
				return nil, status.Error(codes.Internal, "failed to list artifacts")
			}
			artifacts = append(artifacts, enumerable.Map(rows, dbArtifactToAPIArtifact)...)
		}
		return api.ResponseListArtifacts_builder{Artifacts: artifacts}.Build(), nil
	}
	return nil, status.Error(codes.InvalidArgument, "task_id or repository_id+revision must be specified")
}

func (s *apiService) ListContainerImageRepositories(ctx context.Context, _ *api.RequestListContainerImageRepositories) (*api.ResponseListContainerImageRepositories, error) {
	rows, err := s.dao.Artifact.ListUniqContainerImageRepository(ctx, dao.Sort("repository"))
	if err != nil {
		logger.Log.Warn("Failed to list container image repositories", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to list container image repositories")
	}
	return api.ResponseListContainerImageRepositories_builder{
		Repositories: enumerable.Map(rows, func(a *database.Artifact) string { return a.Repository }),
	}.Build(), nil
}

func (s *apiService) ListArtifactRepositories(ctx context.Context, req *api.RequestListArtifactRepositories) (*api.ResponseListArtifactRepositories, error) {
	if !req.HasType() {
		return nil, status.Error(codes.InvalidArgument, "type is required")
	}
	rows, err := s.dao.Artifact.ListUniqRepositoryByType(ctx, uint32(req.GetType()), dao.Sort("repository"))
	if err != nil {
		logger.Log.Warn("Failed to list artifact repositories", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to list artifact repositories")
	}
	return api.ResponseListArtifactRepositories_builder{
		Repositories: enumerable.Map(rows, func(a *database.Artifact) string { return a.Repository }),
	}.Build(), nil
}

func (s *apiService) GetLatestArtifact(ctx context.Context, req *api.RequestGetLatestArtifact) (*api.ResponseGetLatestArtifact, error) {
	if req.GetRepository() == "" || req.GetReference() == "" {
		return nil, status.Error(codes.InvalidArgument, "repository and reference are required")
	}
	rows, err := s.dao.Artifact.ListByRepositoryAndReference(ctx, req.GetRepository(), req.GetReference(), dao.Sort("task_id"), dao.Desc, dao.Limit(1))
	if err != nil {
		logger.Log.Warn("Failed to get the latest artifact", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to get the latest artifact")
	}
	if len(rows) == 0 {
		return nil, status.Error(codes.NotFound, "artifact is not found")
	}
	return api.ResponseGetLatestArtifact_builder{Artifact: dbArtifactToAPIArtifact(rows[0])}.Build(), nil
}

func (s *apiService) ListArtifactPublishedRules(ctx context.Context, req *api.RequestListArtifactPublishedRules) (*api.ResponseListArtifactPublishedRules, error) {
	if req.GetArtifact() == "" {
		return nil, status.Error(codes.InvalidArgument, "artifact is required")
	}
	rows, err := s.dao.ArtifactPublishedRule.ListByArtifact(ctx, req.GetArtifact())
	if err != nil {
		logger.Log.Warn("Failed to list artifact_published_rule", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to list artifact_published_rule")
	}

	repoCache := make(map[int32]*model.Repository)
	rules := make([]*model.ArtifactPublishedRule, 0, len(rows))
	for _, r := range rows {
		repo, ok := repoCache[r.RepositoryId]
		if !ok {
			sr, err := s.dao.Repository.Select(ctx, r.RepositoryId)
			if err != nil {
				logger.Log.Warn("Failed to load source_repository for artifact_published_rule", logger.E(err))
				continue
			}
			repo = s.dbRepoToAPIRepo(sr)
			repoCache[r.RepositoryId] = repo
		}
		conf := &config.ArtifactPublishedRule{}
		if err := json.Unmarshal(r.Configuration, conf); err != nil {
			logger.Log.Warn("Failed to decode artifact_published_rule", logger.E(err), slog.String("name", r.Name))
			continue
		}
		rule := model.ArtifactPublishedRule_builder{Repository: repo, Name: new(r.Name), Artifact: new(r.Artifact)}.Build()
		switch {
		case conf.Replace != nil:
			rule.SetReplace(model.ArtifactPublishedRuleReplace_builder{Path: new(conf.Replace.Path)}.Build())
		case conf.KustomizeImage != nil:
			rule.SetKustomizeImage(model.ArtifactPublishedRuleKustomizeImage_builder{
				Path: new(conf.KustomizeImage.Path),
				Name: new(conf.KustomizeImage.Name),
			}.Build())
		case conf.CUEImage != nil:
			rule.SetCueImage(model.ArtifactPublishedRuleCUEImage_builder{
				Path:  new(conf.CUEImage.Path),
				Field: new(conf.CUEImage.Field),
			}.Build())
		}
		rules = append(rules, rule)
	}
	return api.ResponseListArtifactPublishedRules_builder{Rules: rules}.Build(), nil
}

func (s *apiService) GetLogs(ctx context.Context, req *api.RequestGetLogs) (*api.ResponseGetLogs, error) {
	var filter *regexp.Regexp
	if req.GetFilter() != "" {
		f, err := regexp.Compile(req.GetFilter())
		if err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "invalid filter: %v", err)
		}
		filter = f
	}
	task, err := s.dao.Task.Select(ctx, req.GetTaskId())
	if err != nil {
		return nil, status.Error(codes.NotFound, "task not found")
	}
	if task.LogFile == "" {
		return nil, status.Error(codes.NotFound, "the task has no log")
	}
	body, err := ReadLog(ctx, s.logStorage, task.LogFile, filter)
	if err != nil {
		logger.Log.Warn("Failed to read the log", logger.E(err), slog.Int("task_id", int(task.Id)))
		return nil, status.Error(codes.Internal, "failed to read the log")
	}
	return api.ResponseGetLogs_builder{Body: new(strings.ToValidUTF8(body, "\uFFFD"))}.Build(), nil
}

func dbArtifactToAPIArtifact(a *database.Artifact) *model.Artifact {
	return model.Artifact_builder{
		Id:         new(a.Id),
		TaskId:     new(a.TaskId),
		Type:       new(model.ArtifactType(a.Type)),
		Hash:       new(a.Hash),
		Name:       new(a.Name),
		Repository: new(a.Repository),
		Reference:  new(a.Reference),
		Size:       new(a.Size),
		CreatedAt:  timestamppb.New(a.CreatedAt),
	}.Build()
}

// SyncArtifacts records a production row for the task for every artifact whose
// content is already stored (reusing the existing storage location, no bytes
// needed) and returns the content hashes not yet stored, which the sidecar then
// uploads. This keeps per-commit transmission minimal while still recording which
// artifacts each commit produced.
//
// Whether the content is already stored is decided only by the rows in the
// artifact table. It intentionally does not check that the content still exists
// in the registry: doing so would force the registry to keep every past
// artifact forever.
func (s *apiService) SyncArtifacts(ctx context.Context, req *api.RequestSyncArtifacts) (*api.ResponseSyncArtifacts, error) {
	var newHashes []string
	seen := set.New[string]()
	for _, a := range req.GetArtifacts() {
		h := a.GetHash()
		if h == "" {
			continue
		}
		if seen.Has(h) {
			continue
		}
		seen.Add(h)

		existing, err := s.dao.Artifact.ListByHash(ctx, h)
		if err != nil {
			logger.Log.Warn("Failed to look up artifact by hash", logger.E(err))
			return nil, status.Error(codes.Internal, "failed to look up artifact")
		}
		if len(existing) == 0 {
			newHashes = append(newHashes, h) // content not stored yet: needs upload
			continue
		}
		if _, err := s.dao.Artifact.Create(ctx, &database.Artifact{
			TaskId:     req.GetTaskId(),
			Type:       database.ArtifactType(a.GetType()),
			Hash:       h,
			Name:       a.GetName(),
			Repository: existing[0].Repository,
			Reference:  existing[0].Reference,
			Size:       existing[0].Size,
		}); err != nil {
			logger.Log.Warn("Failed to record existing artifact", logger.E(err), slog.String("hash", h))
		}
	}
	return api.ResponseSyncArtifacts_builder{NewHashes: newHashes}.Build(), nil
}

// UploadArtifact receives a single artifact (metadata first, then content
// chunks), verifies its declared hash, pushes the content to the OCI registry
// and records a row in the artifact table. It is disabled when the builder has
// no artifact registry configured.
func (s *apiService) UploadArtifact(stream grpc.ClientStreamingServer[api.RequestUploadArtifact, api.ResponseUploadArtifact]) error {
	if s.artifactRegistry == nil {
		return status.Error(codes.FailedPrecondition, "artifact registry is not configured")
	}
	meta, data, err := collectUpload(stream.Recv)
	if err != nil {
		return err
	}
	res, err := s.storeArtifact(stream.Context(), meta, data)
	if err != nil {
		return err
	}
	return stream.SendAndClose(res)
}

// storeArtifact verifies the declared hash, pushes the content to the OCI
// registry and records a row in the artifact table. It is separated from the
// stream handling so it can be unit-tested without a fake gRPC stream.
func (s *apiService) storeArtifact(ctx context.Context, meta *api.ArtifactUploadMeta, data []byte) (*api.ResponseUploadArtifact, error) {
	if !meta.HasArtifact() {
		return nil, status.Error(codes.InvalidArgument, "missing artifact metadata")
	}
	ref := meta.GetArtifact()
	if ref.GetHash() == "" {
		return nil, status.Error(codes.InvalidArgument, "missing artifact hash")
	}

	tag := strconv.Itoa(int(meta.GetTaskId()))
	var reference string
	var err error
	switch ref.GetType() {
	case api.ArtifactType_ARTIFACT_TYPE_BINARY, api.ArtifactType_ARTIFACT_TYPE_K8S_MANIFEST:
		if meta.GetFilename() == "" {
			return nil, status.Error(codes.InvalidArgument, "missing filename")
		}
		sum := sha256.Sum256(data)
		if got := hex.EncodeToString(sum[:]); got != ref.GetHash() {
			return nil, status.Errorf(codes.InvalidArgument, "content hash mismatch: got %s, declared %s", got, ref.GetHash())
		}
		artifactType, mediaType := fileArtifactMediaTypes(ref.GetType())
		reference, err = s.artifactRegistry.PushFile(ctx, ref.GetRepository(), tag, artifactType, mediaType, meta.GetFilename(), data)
	case api.ArtifactType_ARTIFACT_TYPE_CONTAINER_IMAGE:
		reference, err = s.artifactRegistry.PushImage(ctx, ref.GetRepository(), tag, ref.GetHash(), bytes.NewReader(data))
	default:
		return nil, status.Error(codes.InvalidArgument, "unknown artifact type")
	}
	if err != nil {
		logger.Log.Warn("Failed to push artifact to registry", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to store artifact")
	}

	artifact, err := s.dao.Artifact.Create(ctx, &database.Artifact{
		TaskId:     meta.GetTaskId(),
		Type:       database.ArtifactType(ref.GetType()),
		Hash:       ref.GetHash(),
		Name:       ref.GetName(),
		Repository: ref.GetRepository(),
		Reference:  reference,
		Size:       int64(len(data)),
	})
	if err != nil {
		// A retry races on the unique (task, hash) index. Treat a duplicate as
		// success: the content is stored either way.
		if rows, e := s.dao.Artifact.ListByHash(ctx, ref.GetHash()); e == nil && len(rows) > 0 {
			return api.ResponseUploadArtifact_builder{Repository: new(rows[0].Repository), Reference: new(rows[0].Reference)}.Build(), nil
		}
		logger.Log.Warn("Failed to record artifact", logger.E(err))
		return nil, status.Error(codes.Internal, "failed to record artifact")
	}
	if s.artifactEventPublisher != nil {
		ev := model.ArtifactPublishedEvent_builder{ArtifactId: new(artifact.Id), TaskId: new(artifact.TaskId)}.Build()
		if err := s.artifactEventPublisher.PublishArtifactPublished(ctx, ev); err != nil {
			logger.Log.Warn("Failed to publish the event of the artifact", logger.E(err), slog.Int("artifact_id", int(artifact.Id)))
		}
	}
	return api.ResponseUploadArtifact_builder{Repository: new(ref.GetRepository()), Reference: new(reference)}.Build(), nil
}

// collectUpload assembles an UploadArtifact stream: the first message must carry
// the metadata, the rest the content bytes. Split out from the RPC method so the
// assembly logic is unit-testable with a fake recv.
func collectUpload(recv func() (*api.RequestUploadArtifact, error)) (*api.ArtifactUploadMeta, []byte, error) {
	var meta *api.ArtifactUploadMeta
	var buf bytes.Buffer
	for {
		msg, err := recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, nil, err
		}
		switch {
		case msg.HasMeta():
			if meta != nil {
				return nil, nil, status.Error(codes.InvalidArgument, "duplicate metadata message")
			}
			meta = msg.GetMeta()
		case msg.HasChunk():
			if meta == nil {
				return nil, nil, status.Error(codes.InvalidArgument, "metadata must be the first message")
			}
			if buf.Len()+len(msg.GetChunk()) > maxArtifactSize {
				return nil, nil, status.Error(codes.InvalidArgument, "artifact exceeds maximum size")
			}
			buf.Write(msg.GetChunk())
		}
	}
	if meta == nil {
		return nil, nil, status.Error(codes.InvalidArgument, "no metadata received")
	}
	return meta, buf.Bytes(), nil
}

// fileArtifactMediaTypes returns the OCI artifactType of the manifest and the
// media type of the layer used when storing a file artifact of type t.
func fileArtifactMediaTypes(t api.ArtifactType) (artifactType, mediaType string) {
	switch t {
	case api.ArtifactType_ARTIFACT_TYPE_K8S_MANIFEST:
		return "application/vnd.mono.build.k8s-manifest", "application/yaml"
	default:
		return "application/vnd.mono.build.binary", "application/octet-stream"
	}
}

type LogStorage interface {
	Get(ctx context.Context, name string) (*storage.Object, error)
}

// ReadLog returns the log of the task at path. When filter is not nil, only the lines which match filter are returned
// and each line ends with a newline.
func ReadLog(ctx context.Context, s LogStorage, path string, filter *regexp.Regexp) (string, error) {
	obj, err := s.Get(ctx, path)
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	defer obj.Body.Close()

	if filter == nil {
		buf, err := io.ReadAll(obj.Body)
		if err != nil {
			return "", xerrors.WithStack(err)
		}
		return string(buf), nil
	}

	var b strings.Builder
	r := bufio.NewReader(obj.Body)
	for {
		line, err := r.ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return "", xerrors.WithStack(err)
		}
		line = strings.TrimSuffix(line, "\n")
		if line != "" && filter.MatchString(line) {
			b.WriteString(line)
			b.WriteByte('\n')
		}
		if err != nil {
			break
		}
	}
	return b.String(), nil
}

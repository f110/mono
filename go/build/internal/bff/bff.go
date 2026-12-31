package bff

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"strings"

	"connectrpc.com/connect"
	"github.com/rs/cors"
	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/connectivity"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/durationpb"
	"gopkg.in/yaml.v3"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/apiserver"
	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/model"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/http/httpserver"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/storage"
)

type Builder interface {
	Build(ctx context.Context, repo *database.SourceRepository, job *config.JobV2, revision, bazelVersion, command string, targets, platforms []string, via string, isMainBranch bool) ([]*database.Task, error)
}

type BFF struct {
	*http.Server

	apiClient     api.APIClient
	gitDataClient gitapi.GitDataClient
	logStorage    apiserver.LogStorage
}

func NewBFF(addr string, grpcConn *grpc.ClientConn, apiClient api.APIClient, gitDataClient gitapi.GitDataClient, bucket string, s3Opt storage.S3Options, assetsDir string) *BFF {
	b := &BFF{
		apiClient:     apiClient,
		gitDataClient: gitDataClient,
		logStorage:    storage.NewS3(bucket, s3Opt),
	}
	mux := http.NewServeMux()
	mux.Handle(NewBFFHandler(b, connect.WithInterceptors(newAccessLogInterceptor())))
	mux.HandleFunc("GET /liveness", func(_ http.ResponseWriter, _ *http.Request) {})
	mux.HandleFunc("GET /readiness", func(w http.ResponseWriter, _ *http.Request) {
		switch grpcConn.GetState() {
		case connectivity.Idle, connectivity.Connecting, connectivity.Ready:
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
	})
	if assetsDir != "" {
		mux.Handle("/", httpserver.SinglePageApplication(assetsDir))
	}
	c := cors.New(cors.Options{
		AllowOriginFunc:  func(_ string) bool { return true },
		AllowedHeaders:   []string{"Connect-Protocol-Version", "Content-Type"},
		AllowCredentials: true,
	})
	b.Server = &http.Server{
		Addr:      addr,
		Handler:   c.Handler(mux),
		Protocols: new(http.Protocols),
	}
	b.Server.Protocols.SetHTTP1(true)
	b.Server.Protocols.SetHTTP2(true)
	b.Server.Protocols.SetUnencryptedHTTP2(true)
	return b
}

func (b *BFF) Start() error {
	return b.Server.ListenAndServe()
}

func (b *BFF) ListRepositories(ctx context.Context, _ *connect.Request[RequestListRepositories]) (*connect.Response[ResponseListRepositories], error) {
	allRepo, err := b.apiClient.ListRepositories(ctx, api.RequestListRepositories_builder{}.Build())
	if err != nil {
		logger.Log.Warn("Failed to list repositories", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	repositories := enumerable.Map(allRepo.GetRepositories(), func(v *model.Repository) *model.Repository {
		return model.Repository_builder{
			Id:           new(v.GetId()),
			Name:         new(v.GetName()),
			Url:          new(v.GetUrl()),
			Private:      new(v.GetPrivate()),
			HeadRevision: new(v.GetHeadRevision()),
		}.Build()
	})
	return connect.NewResponse(ResponseListRepositories_builder{Repositories: repositories}.Build()), nil
}

func (b *BFF) ListTasks(ctx context.Context, req *connect.Request[RequestListTasks]) (*connect.Response[ResponseListTasks], error) {
	if req.Msg.HasTaskId() && req.Msg.HasRepositoryId() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("can not specify task_id and repository_id at the same time"))
	}

	var ids []int32
	if req.Msg.HasTaskId() {
		ids = []int32{req.Msg.GetTaskId()}
	}
	var repositoryIds []int32
	if req.Msg.HasRepositoryId() {
		repositoryIds = []int32{req.Msg.GetRepositoryId()}
	}
	var pageToken *string
	if req.Msg.HasPageToken() {
		pageToken = new(req.Msg.GetPageToken())
	}
	var pageSize *int32
	if req.Msg.HasPageSize() {
		pageSize = new(req.Msg.GetPageSize())
	}
	tasks, err := b.apiClient.ListTasks(ctx, api.RequestListTasks_builder{Ids: ids, RepositoryIds: repositoryIds, PageToken: pageToken, PageSize: pageSize}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	if len(tasks.GetTasks()) == 0 {
		return nil, connect.NewError(connect.CodeNotFound, nil)
	}
	var nextPageToken *string
	if tasks.HasNextPageToken() {
		nextPageToken = new(tasks.GetNextPageToken())
	}

	apiTasks := tasks.GetTasks()
	repositoryIDs := enumerable.Uniq(enumerable.Map(apiTasks, func(v *model.Task) int32 { return v.GetRepositoryId() }), func(t int32) int32 { return t })
	repositories, err := b.apiClient.ListRepositories(ctx, api.RequestListRepositories_builder{Ids: repositoryIDs}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}

	repositoriesMap := make(map[int32]*model.Repository)
	for _, v := range repositories.GetRepositories() {
		repositoriesMap[v.GetId()] = v
	}
	var bffTasks []*BFFTask
	if req.Msg.HasTaskId() {
		bffTasks = enumerable.Map(enumerable.FindAll(tasks.GetTasks(), func(v *model.Task) bool { return v.GetId() == req.Msg.GetTaskId() }), b.apiTaskToBFFTask(repositoriesMap))
	} else if req.Msg.HasRepositoryId() {
		bffTasks = enumerable.Map(enumerable.FindAll(tasks.GetTasks(), func(v *model.Task) bool { return v.GetRepositoryId() == req.Msg.GetRepositoryId() }), b.apiTaskToBFFTask(repositoriesMap))
	} else {
		bffTasks = enumerable.Map(tasks.GetTasks(), b.apiTaskToBFFTask(repositoriesMap))
	}

	return connect.NewResponse(ResponseListTasks_builder{Tasks: bffTasks, NextPageToken: nextPageToken}.Build()), nil
}

func (*BFF) apiTaskToBFFTask(repositories map[int32]*model.Repository) func(*model.Task) *BFFTask {
	return func(v *model.Task) *BFFTask {
		u, err := url.Parse(repositories[v.GetRepositoryId()].GetUrl())
		var revisionURL string
		if err == nil {
			switch u.Hostname() {
			case "github.com":
				revisionURL = fmt.Sprintf("%s/commit/%s", repositories[v.GetRepositoryId()].GetUrl(), v.GetRevision())
			}
		}
		return BFFTask_builder{
			Id:                     new(v.GetId()),
			Repository:             repositories[v.GetRepositoryId()],
			JobName:                new(v.GetJobName()),
			ParsedJobConfiguration: new(v.GetParsedJobConfiguration()),
			Revision:               new(v.GetRevision()),
			BazelVersion:           new(v.GetBazelVersion()),
			Command:                new(v.GetCommand()),
			IsTrunk:                new(v.GetIsTrunk()),
			Success:                new(v.GetSuccess()),
			LogFile:                new(v.GetLogFile()),
			Targets:                v.GetTargets(),
			Platform:               new(v.GetPlatform()),
			Via:                    new(v.GetVia()),
			ConfigName:             new(v.GetConfigName()),
			Node:                   new(v.GetNode()),
			Manifest:               new(v.GetManifest()),
			Container:              new(v.GetContainer()),
			ExecutedTestsCount:     new(v.GetExecutedTestsCount()),
			SucceededTestsCount:    new(v.GetSucceededTestsCount()),
			StartAt:                v.GetStartAt(),
			FinishedAt:             v.GetFinishedAt(),
			CreatedAt:              v.GetCreatedAt(),
			UpdatedAt:              v.GetUpdatedAt(),
			RepositoryUrl:          new(repositories[v.GetRepositoryId()].GetUrl()),
			RevisionUrl:            new(revisionURL),
			CpuLimit:               new(v.GetCpuLimit()),
			MemoryLimit:            new(v.GetMemoryLimit()),
			TestReports:            v.GetTestReports(),
			Duration:               durationpb.New(v.GetFinishedAt().AsTime().Sub(v.GetStartAt().AsTime())),
			BuildMetrics:           v.GetBuildMetrics(),
		}.Build()
	}
}

func (b *BFF) GetLogs(ctx context.Context, req *connect.Request[RequestGetLogs]) (*connect.Response[ResponseGetLogs], error) {
	tasks, err := b.apiClient.ListTasks(ctx, api.RequestListTasks_builder{Ids: []int32{req.Msg.GetTaskId()}}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	if len(tasks.GetTasks()) != 1 {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("invalid task id"))
	}
	body, err := apiserver.ReadLog(ctx, b.logStorage, tasks.GetTasks()[0].GetLogFile(), nil)
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseGetLogs_builder{Body: new(strings.ToValidUTF8(body, "\uFFFD"))}.Build()), nil
}

func (b *BFF) GetServerInfo(ctx context.Context, _ *connect.Request[RequestGetServerInfo]) (*connect.Response[ResponseGetServerInfo], error) {
	res, err := b.apiClient.GetServerInfo(ctx, api.RequestGetServerInfo_builder{}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseGetServerInfo_builder{
		SupportedBazelVersions: res.GetSupportedBazelVersions(),
		SchemaVersion:          new(res.GetSchemaVersion()),
		Config:                 convertServerConfig(res.GetConfig()),
		CommitSha:              new(res.GetCommitSha()),
		CommitTime:             res.GetCommitTime(),
	}.Build()), nil
}

// convertServerConfig maps the api ServerConfig into the bff ServerConfig. Both
// messages share the same shape; they differ only by proto package.
func convertServerConfig(c *api.ServerConfig) *ServerConfig {
	if c == nil {
		return nil
	}
	return ServerConfig_builder{
		Dev:                         new(c.GetDev()),
		LeaderElection:              new(c.GetLeaderElection()),
		Namespace:                   new(c.GetNamespace()),
		UseBazelisk:                 new(c.GetUseBazelisk()),
		DefaultBazelVersion:         new(c.GetDefaultBazelVersion()),
		RemoteCache:                 new(c.GetRemoteCache()),
		TaskCpuLimit:                new(c.GetTaskCpuLimit()),
		TaskMemoryLimit:             new(c.GetTaskMemoryLimit()),
		GcEnabled:                   new(c.GetGcEnabled()),
		GitDataServiceUrl:           new(c.GetGitDataServiceUrl()),
		GitDataUpdaterUrl:           new(c.GetGitDataUpdaterUrl()),
		ExternalReleasePollInterval: new(c.GetExternalReleasePollInterval()),
		EventReconcileInterval:      new(c.GetEventReconcileInterval()),
		GithubAppId:                 new(c.GetGithubAppId()),
		VaultAddr:                   new(c.GetVaultAddr()),
		DashboardUrl:                new(c.GetDashboardUrl()),
		EmulateJobControl:           new(c.GetEmulateJobControl()),
	}.Build()
}

func (b *BFF) ListJobs(ctx context.Context, req *connect.Request[RequestListJobs]) (*connect.Response[ResponseListJobs], error) {
	jobs, err := b.apiClient.ListJobs(ctx, api.RequestListJobs_builder{RepositoryId: new(req.Msg.GetRepositoryId())}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}

	return connect.NewResponse(ResponseListJobs_builder{
		Jobs: jobs.GetJobs(),
	}.Build()), nil
}

func (b *BFF) InvokeJob(ctx context.Context, req *connect.Request[RequestInvokeJob]) (*connect.Response[ResponseInvokeJob], error) {
	if !req.Msg.HasRepositoryId() || !req.Msg.HasJobName() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("repository_id and job_name must be specified"))
	}
	_, err := b.apiClient.InvokeJob(ctx, api.RequestInvokeJob_builder{RepositoryId: new(req.Msg.GetRepositoryId()), JobName: new(req.Msg.GetJobName()), Params: req.Msg.GetParams(), Revision: new(req.Msg.GetRevision())}.Build())
	if err != nil {
		logger.Log.Info("failed to invoke job", slog.Int("repository_id", int(req.Msg.GetRepositoryId())), slog.String("job_name", req.Msg.GetJobName()))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseInvokeJob_builder{}.Build()), nil
}

func (b *BFF) SaveRepository(ctx context.Context, req *connect.Request[RequestSaveRepository]) (*connect.Response[ResponseSaveRepository], error) {
	if !req.Msg.HasRepository() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("missing repository"))
	}
	if req.Msg.GetRepository().HasId() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("mutating the repository is not supported yet"))
	}

	createdRepository, err := b.apiClient.SaveRepository(ctx, api.RequestSaveRepository_builder{Repository: model.Repository_builder{
		Name:     new(req.Msg.GetRepository().GetName()),
		Url:      new(req.Msg.GetRepository().GetUrl()),
		CloneUrl: new(req.Msg.GetRepository().GetCloneUrl()),
		Private:  new(req.Msg.GetRepository().GetPrivate()),
	}.Build()}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseSaveRepository_builder{Repository: model.Repository_builder{
		Id:       new(createdRepository.GetRepository().GetId()),
		Name:     new(createdRepository.GetRepository().GetName()),
		Url:      new(createdRepository.GetRepository().GetUrl()),
		CloneUrl: new(createdRepository.GetRepository().GetCloneUrl()),
		Private:  new(createdRepository.GetRepository().GetPrivate()),
	}.Build()}.Build()), nil
}

func (b *BFF) RemoveRepository(ctx context.Context, req *connect.Request[RequestRemoveRepository]) (*connect.Response[ResponseRemoveRepository], error) {
	_, err := b.apiClient.DeleteRepository(ctx, api.RequestDeleteRepository_builder{RepositoryId: new(req.Msg.GetRepositoryId())}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseRemoveRepository_builder{}.Build()), nil
}

func (b *BFF) RestartTask(ctx context.Context, req *connect.Request[RequestRestartTask]) (*connect.Response[ResponseRestartTask], error) {
	_, err := b.apiClient.InvokeJob(ctx, api.RequestInvokeJob_builder{TaskId: new(req.Msg.GetTaskId())}.Build())
	if err != nil {
		logger.Log.Error("Failed to restart task", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseRestartTask_builder{}.Build()), nil
}

func (b *BFF) ForceStopTask(ctx context.Context, req *connect.Request[RequestForceStopTask]) (*connect.Response[ResponseForceStopTask], error) {
	if !req.Msg.HasTaskId() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("task id must be specified"))
	}
	_, err := b.apiClient.ForceStopTask(ctx, api.RequestForceStopTask_builder{TaskId: new(req.Msg.GetTaskId())}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseForceStopTask_builder{}.Build()), nil
}

// CompleteTask forces a task's Job into a terminal state. Only usable in the
// local kwok dev environment; the api server rejects it otherwise.
func (b *BFF) CompleteTask(ctx context.Context, req *connect.Request[RequestCompleteTask]) (*connect.Response[ResponseCompleteTask], error) {
	if !req.Msg.HasTaskId() {
		return nil, connect.NewError(connect.CodeInvalidArgument, xerrors.New("task id must be specified"))
	}
	_, err := b.apiClient.CompleteTask(ctx, api.RequestCompleteTask_builder{TaskId: new(req.Msg.GetTaskId()), Success: new(req.Msg.GetSuccess())}.Build())
	if err != nil {
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseCompleteTask_builder{}.Build()), nil
}

func (b *BFF) ListGithubEvents(ctx context.Context, req *connect.Request[RequestListGithubEvents]) (*connect.Response[ResponseListGithubEvents], error) {
	apiReq := api.RequestListGithubEvents_builder{}
	if req.Msg.HasEventId() {
		apiReq.EventId = new(req.Msg.GetEventId())
	}
	res, err := b.apiClient.ListGithubEvents(ctx, apiReq.Build())
	if err != nil {
		if status.Code(err) == codes.NotFound {
			return nil, connect.NewError(connect.CodeNotFound, err)
		}
		logger.Log.Warn("Failed to list github_event", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	events := res.GetEvents()
	for _, ev := range events {
		if y := jsonStatusToYAML(ev.GetStatus()); y != "" {
			ev.SetStatus(y)
		}
	}
	return connect.NewResponse(ResponseListGithubEvents_builder{Events: events}.Build()), nil
}

// jsonStatusToYAML converts the reconciler's status JSON to a YAML document
// for the dashboard, which renders the field as preformatted text. Returns
// the empty string when the input is empty or not parseable as JSON; the
// caller leaves the original value in place in that case.
func jsonStatusToYAML(raw string) string {
	if raw == "" {
		return ""
	}
	var v any
	if err := json.Unmarshal([]byte(raw), &v); err != nil {
		return ""
	}
	out, err := yaml.Marshal(v)
	if err != nil {
		return ""
	}
	return string(out)
}

func (b *BFF) ListExternalReleaseTriggers(ctx context.Context, req *connect.Request[RequestListExternalReleaseTriggers]) (*connect.Response[ResponseListExternalReleaseTriggers], error) {
	apiReq := api.RequestListExternalReleaseTriggers_builder{}
	if req.Msg.HasRepositoryId() {
		apiReq.RepositoryId = new(req.Msg.GetRepositoryId())
	}
	res, err := b.apiClient.ListExternalReleaseTriggers(ctx, apiReq.Build())
	if err != nil {
		logger.Log.Warn("Failed to list external_release_trigger", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	return connect.NewResponse(ResponseListExternalReleaseTriggers_builder{Triggers: res.GetTriggers()}.Build()), nil
}

func (b *BFF) ListArtifacts(ctx context.Context, req *connect.Request[RequestListArtifacts]) (*connect.Response[ResponseListArtifacts], error) {
	apiReq := api.RequestListArtifacts_builder{}
	if req.Msg.HasTaskId() {
		apiReq.TaskId = new(req.Msg.GetTaskId())
	}
	if req.Msg.HasRepositoryId() {
		apiReq.RepositoryId = new(req.Msg.GetRepositoryId())
	}
	if req.Msg.HasRevision() {
		apiReq.Revision = new(req.Msg.GetRevision())
	}
	res, err := b.apiClient.ListArtifacts(ctx, apiReq.Build())
	if err != nil {
		logger.Log.Warn("Failed to list artifacts", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	artifacts := enumerable.Map(res.GetArtifacts(), apiArtifactToBFFArtifact)
	return connect.NewResponse(ResponseListArtifacts_builder{Artifacts: artifacts}.Build()), nil
}

func apiArtifactToBFFArtifact(a *model.Artifact) *BFFArtifact {
	return BFFArtifact_builder{
		Id:        new(a.GetId()),
		TaskId:    new(a.GetTaskId()),
		Type:      new(a.GetType()),
		Name:      new(a.GetName()),
		Registry:  new(a.GetRepository()),
		Digest:    new(normalizeDigest(a.GetHash())),
		Tag:       new(artifactTag(a.GetReference())),
		Size:      new(a.GetSize()),
		CreatedAt: a.GetCreatedAt(),
	}.Build()
}

// normalizeDigest returns the content digest in the canonical "sha256:<hex>"
// form. File artifacts store a bare hex sha256; image artifacts already carry
// the algorithm prefix.
func normalizeDigest(hash string) string {
	if hash == "" || strings.Contains(hash, ":") {
		return hash
	}
	return "sha256:" + hash
}

// artifactTag reports the tag an artifact is addressed by, or "" when it is
// stored under its content digest (the reference is a digest, not a tag).
func artifactTag(reference string) string {
	if strings.HasPrefix(reference, "sha256:") {
		return ""
	}
	return reference
}

func (b *BFF) ListGitData(ctx context.Context, _ *connect.Request[RequestListGitData]) (*connect.Response[ResponseListGitData], error) {
	if b.gitDataClient == nil {
		return nil, connect.NewError(connect.CodeFailedPrecondition, xerrors.New("git-data-service is not configured"))
	}
	res, err := b.gitDataClient.ListRepositories(ctx, &gitapi.RequestListRepositories{})
	if err != nil {
		logger.Log.Warn("Failed to list git-data repositories", logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	repositories := enumerable.Map(res.GetRepositories(), func(v *gitapi.Repository) *GitDataRepository {
		return GitDataRepository_builder{
			Name:          new(v.GetName()),
			DefaultBranch: new(v.GetDefaultBranch()),
			Url:           new(v.GetUrl()),
		}.Build()
	})
	return connect.NewResponse(ResponseListGitData_builder{Repositories: repositories}.Build()), nil
}

func (b *BFF) GetGitDataStatistics(ctx context.Context, req *connect.Request[RequestGetGitDataStatistics]) (*connect.Response[ResponseGetGitDataStatistics], error) {
	if b.gitDataClient == nil {
		return nil, connect.NewError(connect.CodeFailedPrecondition, xerrors.New("git-data-service is not configured"))
	}
	res, err := b.gitDataClient.GetRepositoryStatistics(ctx, &gitapi.RequestGetRepositoryStatistics{Repo: req.Msg.GetRepo()})
	if err != nil {
		logger.Log.Warn("Failed to get git-data statistics", slog.String("repo", req.Msg.GetRepo()), logger.E(err))
		return nil, connect.NewError(connect.CodeInternal, err)
	}
	out := ResponseGetGitDataStatistics_builder{}
	if commit := res.GetHeadCommit(); commit != nil {
		out.HeadCommitSha = new(commit.GetSha())
		out.HeadCommitMessage = new(commit.GetMessage())
		if author := commit.GetAuthor(); author != nil {
			out.HeadCommitAuthor = new(author.GetName())
		}
		if committer := commit.GetCommitter(); committer != nil {
			out.HeadCommitWhen = committer.GetWhen()
		}
	}
	return connect.NewResponse(out.Build()), nil
}

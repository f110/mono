package apiserver

import (
	"context"
	"regexp"
	"testing"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/build/internal/database/dao/daotest"
	"go.f110.dev/mono/go/build/model"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/storage"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestExtractRepositoryFromPayload(t *testing.T) {
	cases := []struct {
		name     string
		payload  string
		wantName string
		wantURL  string
	}{
		{
			name:     "pull_request style payload",
			payload:  `{"action":"opened","repository":{"full_name":"f110/ops","html_url":"https://github.com/f110/ops"}}`,
			wantName: "f110/ops",
			wantURL:  "https://github.com/f110/ops",
		},
		{
			name:     "empty payload",
			payload:  ``,
			wantName: "",
			wantURL:  "",
		},
		{
			name:     "no repository field",
			payload:  `{"action":"created"}`,
			wantName: "",
			wantURL:  "",
		},
		{
			name:     "malformed JSON falls back to empty",
			payload:  `{"action": broken`,
			wantName: "",
			wantURL:  "",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			gotName, gotURL := extractRepositoryFromPayload([]byte(tc.payload))
			assertion.Equal(t, tc.wantName, gotName)
			assertion.Equal(t, tc.wantURL, gotURL)
		})
	}
}

const pastRevision = "0123456789abcdef0123456789abcdef01234567"

type fakeBuilder struct {
	Builder
	job          *config.JobV2
	revision     string
	bazelVersion string
	isMainBranch bool
}

func (b *fakeBuilder) Build(_ context.Context, _ *database.SourceRepository, job *config.JobV2, revision, bazelVersion, _ string, _, _ []string, _ string, isMainBranch bool) ([]*database.Task, error) {
	b.job = job
	b.revision = revision
	b.bazelVersion = bazelVersion
	b.isMainBranch = isMainBranch
	return []*database.Task{{Id: 1}}, nil
}

type fakeGitDataClient struct {
	gitapi.GitDataClient
}

func (*fakeGitDataClient) GetReference(_ context.Context, _ *gitapi.RequestGetReference, _ ...grpc.CallOption) (*gitapi.ResponseGetReference, error) {
	return &gitapi.ResponseGetReference{Ref: &gitapi.Reference{Hash: "abcdef"}}, nil
}

func (*fakeGitDataClient) GetCommit(_ context.Context, req *gitapi.RequestGetCommit, _ ...grpc.CallOption) (*gitapi.ResponseGetCommit, error) {
	if req.GetRepo() != "heimdallr" || req.GetSha() != pastRevision {
		return nil, status.Error(codes.NotFound, "commit not found")
	}
	return &gitapi.ResponseGetCommit{Commit: &gitapi.Commit{Sha: req.GetSha()}}, nil
}

func (*fakeGitDataClient) GetFile(_ context.Context, req *gitapi.RequestGetFile, _ ...grpc.CallOption) (*gitapi.ResponseGetFile, error) {
	if req.GetRepo() != "heimdallr" || req.GetRef() != pastRevision || req.GetPath() != ".bazelversion" {
		return nil, status.Error(codes.NotFound, "file not found")
	}
	return &gitapi.ResponseGetFile{Content: []byte("8.0.0\n")}, nil
}

func newJobDAO(t *testing.T, job *config.JobV2) *daotest.Job {
	conf, err := config.MarshalJob(job)
	assertion.MustNoError(t, err)
	m := daotest.NewJob()
	m.RegisterSelect(1, job.Name, &database.Job{RepositoryId: 1, Name: job.Name, Configuration: conf})
	m.RegisterListByRepositoryId(1, []*database.Job{{RepositoryId: 1, Name: job.Name, Configuration: conf}}, nil)
	return m
}

func TestInvokeJob(t *testing.T) {
	job := &config.JobV2{
		Name:      "release",
		Command:   "run",
		Targets:   []string{"//:release"},
		Platforms: []string{"linux_amd64"},
		Params:    map[string]*config.Param{"version": {Required: true}},
	}

	cases := []struct {
		Name   string
		Params map[string]string
		Args   []string
		Err    bool
	}{
		{Name: "With params", Params: map[string]string{"version": "v0.18.0"}, Args: []string{"--version=v0.18.0"}},
		{Name: "Missing required param", Err: true},
		{Name: "Unknown param", Params: map[string]string{"version": "v0.18.0", "unknown": "foo"}, Err: true},
	}

	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			repoDAO := daotest.NewSourceRepository()
			repoDAO.RegisterSelect(1, &database.SourceRepository{Id: 1, Url: "https://github.com/f110/heimdallr", DefaultBranch: "master"})
			builder := &fakeBuilder{}
			s := &apiService{
				builder:       builder,
				dao:           dao.Options{Repository: repoDAO, Job: newJobDAO(t, job)},
				gitDataClient: &fakeGitDataClient{},
			}

			_, err := s.InvokeJob(context.Background(), api.RequestInvokeJob_builder{RepositoryId: new(int32(1)), JobName: new("release"), Params: tc.Params}.Build())
			if tc.Err {
				assertion.MustError(t, err)
				return
			}
			assertion.MustNoError(t, err)
			assertion.Equal(t, tc.Args, builder.job.Args)
		})
	}
}

func TestInvokeJob_revision(t *testing.T) {
	logger.Init()

	job := &config.JobV2{Name: "test", Command: "test", Targets: []string{"//..."}, Platforms: []string{"linux_amd64"}}

	cases := []struct {
		Name         string
		Revision     string
		WantRevision string
		BazelVersion string
		Code         codes.Code
	}{
		{Name: "Tip of the default branch", WantRevision: "abcdef", BazelVersion: "9.4.0"},
		{Name: "Past commit", Revision: pastRevision, WantRevision: pastRevision, BazelVersion: "8.0.0"},
		{Name: "Abbreviated hash", Revision: pastRevision[:7], Code: codes.InvalidArgument},
		{Name: "Branch name", Revision: "master", Code: codes.InvalidArgument},
		{Name: "Unknown commit", Revision: "ffffffffffffffffffffffffffffffffffffffff", Code: codes.NotFound},
	}

	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			repoDAO := daotest.NewSourceRepository()
			repoDAO.RegisterSelect(1, &database.SourceRepository{Id: 1, Name: "heimdallr", Url: "https://github.com/f110/heimdallr", DefaultBranch: "master", BazelVersion: "9.4.0"})
			builder := &fakeBuilder{}
			s := &apiService{
				builder:       builder,
				dao:           dao.Options{Repository: repoDAO, Job: newJobDAO(t, job)},
				gitDataClient: &fakeGitDataClient{},
			}

			_, err := s.InvokeJob(context.Background(), api.RequestInvokeJob_builder{RepositoryId: new(int32(1)), JobName: new("test"), Revision: new(tc.Revision)}.Build())
			assertion.Equal(t, tc.Code, status.Code(err))
			assertion.Equal(t, tc.WantRevision, builder.revision)
			assertion.Equal(t, tc.BazelVersion, builder.bazelVersion)
			assertion.False(t, builder.isMainBranch)
		})
	}
}

func TestInvokeJob_restartTask(t *testing.T) {
	logger.Init()

	job := &config.JobV2{
		Name:      "test",
		Command:   "test",
		Targets:   []string{"//..."},
		Platforms: []string{"linux_amd64"},
	}
	conf, err := config.MarshalJob(job)
	assertion.MustNoError(t, err)

	cases := []struct {
		Name    string
		IsTrunk bool
	}{
		{Name: "Trunk", IsTrunk: true},
		{Name: "Not trunk", IsTrunk: false},
	}

	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			taskDAO := daotest.NewTask()
			taskDAO.RegisterSelect(1, &database.Task{
				Id:                     1,
				Repository:             &database.SourceRepository{Id: 1, Url: "https://github.com/f110/mono"},
				RepositoryId:           1,
				JobName:                job.Name,
				ParsedJobConfiguration: conf,
				Revision:               "abcdef",
				IsTrunk:                tc.IsTrunk,
			})
			builder := &fakeBuilder{}
			s := &apiService{builder: builder, dao: dao.Options{Task: taskDAO}}

			_, err := s.InvokeJob(context.Background(), api.RequestInvokeJob_builder{TaskId: new(int32(1))}.Build())
			assertion.MustNoError(t, err)
			assertion.Equal(t, builder.isMainBranch, tc.IsTrunk)
		})
	}
}

func TestListJobs(t *testing.T) {
	job := &config.JobV2{
		Name:    "release",
		Command: "run",
		Params: map[string]*config.Param{
			"version": {Description: "Release version", Required: true},
			"branch":  {},
		},
	}
	s := &apiService{dao: dao.Options{Job: newJobDAO(t, job)}}

	res, err := s.ListJobs(context.Background(), api.RequestListJobs_builder{RepositoryId: new(int32(1))}.Build())
	assertion.MustNoError(t, err)
	assertion.Len(t, res.GetJobs(), 1)
	params := res.GetJobs()[0].GetParams()
	assertion.Len(t, params, 2)
	assertion.Equal(t, "branch", params[0].GetName())
	assertion.False(t, params[0].GetRequired())
	assertion.Equal(t, "version", params[1].GetName())
	assertion.Equal(t, "Release version", params[1].GetDescription())
	assertion.True(t, params[1].GetRequired())
}

func TestListRepositories(t *testing.T) {
	t.Run("all", func(t *testing.T) {
		t.Parallel()
		repoDAO := daotest.NewSourceRepository()
		repoDAO.RegisterListAll([]*database.SourceRepository{{Id: 1, Name: "repo1"}, {Id: 2, Name: "repo2"}}, nil)
		s := &apiService{dao: dao.Options{Repository: repoDAO}}

		res, err := s.ListRepositories(context.Background(), &api.RequestListRepositories{})
		assertion.MustNoError(t, err)
		assertion.Len(t, res.GetRepositories(), 2)
	})

	t.Run("by ids", func(t *testing.T) {
		t.Parallel()
		repoDAO := daotest.NewSourceRepository()
		repoDAO.RegisterListAll([]*database.SourceRepository{{Id: 1, Name: "repo1"}, {Id: 2, Name: "repo2"}}, nil)
		repoDAO.RegisterSelectMulti([]int32{1}, []*database.SourceRepository{{Id: 1, Name: "repo1"}})
		s := &apiService{dao: dao.Options{Repository: repoDAO}}

		res, err := s.ListRepositories(context.Background(), api.RequestListRepositories_builder{Ids: []int32{1}}.Build())
		assertion.MustNoError(t, err)
		assertion.Len(t, res.GetRepositories(), 1)
		assertion.Equal(t, int32(1), res.GetRepositories()[0].GetId())
	})
}

func TestSaveRepository(t *testing.T) {
	t.Run("requests clone", func(t *testing.T) {
		t.Parallel()
		cloner := &fakeGitCloner{}
		s := &apiService{dao: dao.Options{Repository: daotest.NewSourceRepository()}, gitCloner: cloner}

		_, err := s.SaveRepository(context.Background(), api.RequestSaveRepository_builder{
			Repository: model.Repository_builder{Name: new("f110/mono"), CloneUrl: new("https://github.com/f110/mono.git")}.Build(),
		}.Build())
		assertion.MustNoError(t, err)
		assertion.Equal(t, []string{"https://github.com/f110/mono.git"}, cloner.urls)
	})

	t.Run("without cloner", func(t *testing.T) {
		t.Parallel()
		s := &apiService{dao: dao.Options{Repository: daotest.NewSourceRepository()}}

		_, err := s.SaveRepository(context.Background(), api.RequestSaveRepository_builder{
			Repository: model.Repository_builder{Name: new("f110/mono"), CloneUrl: new("https://github.com/f110/mono.git")}.Build(),
		}.Build())
		assertion.MustNoError(t, err)
	})
}

type fakeGitCloner struct {
	urls []string
}

func (c *fakeGitCloner) Clone(_ context.Context, url string) error {
	c.urls = append(c.urls, url)
	return nil
}

func TestListTasks(t *testing.T) {
	t.Run("by repository and revisions", func(t *testing.T) {
		t.Parallel()
		taskDAO := daotest.NewTask()
		taskDAO.RegisterListByRevision(1, "rev1", []*database.Task{{Id: 10, RepositoryId: 1, Revision: "rev1"}}, nil)
		taskDAO.RegisterListByRevision(1, "rev2", []*database.Task{{Id: 11, RepositoryId: 1, Revision: "rev2"}}, nil)
		taskDAO.RegisterListByRevision(2, "rev1", nil, nil)
		taskDAO.RegisterListByRevision(2, "rev2", []*database.Task{{Id: 12, RepositoryId: 2, Revision: "rev2"}}, nil)
		testReportDAO := daotest.NewTestReport()
		buildMetricsDAO := daotest.NewBuildMetrics()
		for _, id := range []int32{10, 11, 12} {
			testReportDAO.RegisterListByTaskId(id, nil, nil)
			buildMetricsDAO.RegisterListByTaskId(id, nil, nil)
		}
		s := &apiService{dao: dao.Options{Task: taskDAO, TestReport: testReportDAO, BuildMetrics: buildMetricsDAO}}

		req := &api.RequestListTasks{}
		req.SetRepositoryIds([]int32{1, 2})
		req.SetRevisions([]string{"rev1", "rev2"})
		res, err := s.ListTasks(context.Background(), req)
		assertion.MustNoError(t, err)
		var ids []int32
		for _, v := range res.GetTasks() {
			ids = append(ids, v.GetId())
		}
		assertion.Equal(t, []int32{10, 11, 12}, ids)
	})

	t.Run("revisions without repository is rejected", func(t *testing.T) {
		t.Parallel()
		s := &apiService{}
		req := &api.RequestListTasks{}
		req.SetRevisions([]string{"rev1"})
		_, err := s.ListTasks(context.Background(), req)
		assertion.Error(t, err)
	})
}

func TestGetLogs(t *testing.T) {
	taskDAO := daotest.NewTask()
	taskDAO.RegisterSelect(1, &database.Task{Id: 1, LogFile: "task/1.log"})
	taskDAO.RegisterSelect(2, &database.Task{Id: 2})
	taskDAO.RegisterSelect(3, &database.Task{Id: 3, LogFile: "task/3.log"})
	logStorage := storage.NewMock()
	logStorage.AddTree("task/1.log", []byte("INFO: start\nERROR: failed\nINFO: done\n"))
	logStorage.AddTree("task/3.log", []byte("INFO: start\nERROR: \xfffoo.go\n"))
	s := &apiService{dao: dao.Options{Task: taskDAO}, logStorage: logStorage}

	cases := []struct {
		Name   string
		TaskID int32
		Filter string
		Want   string
		Code   codes.Code
	}{
		{Name: "without the filter", TaskID: 1, Want: "INFO: start\nERROR: failed\nINFO: done\n"},
		{Name: "with the filter", TaskID: 1, Filter: "^ERROR", Want: "ERROR: failed\n"},
		{Name: "the log contains invalid UTF-8", TaskID: 3, Want: "INFO: start\nERROR: \uFFFDfoo.go\n"},
		{Name: "the matched line contains invalid UTF-8", TaskID: 3, Filter: "^ERROR", Want: "ERROR: \uFFFDfoo.go\n"},
		{Name: "invalid filter", TaskID: 1, Filter: "(", Code: codes.InvalidArgument},
		{Name: "the task has no log", TaskID: 2, Code: codes.NotFound},
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			res, err := s.GetLogs(context.Background(), api.RequestGetLogs_builder{TaskId: new(tc.TaskID), Filter: new(tc.Filter)}.Build())
			if tc.Code != codes.OK {
				assertion.Equal(t, tc.Code, status.Code(err))
				return
			}
			assertion.MustNoError(t, err)
			assertion.Equal(t, tc.Want, res.GetBody())
		})
	}
}

func TestReadLog(t *testing.T) {
	st := storage.NewMock()
	st.AddTree("task/1.log", []byte("INFO: start\nERROR: foo failed\nINFO: done\nERROR: bar failed"))

	cases := []struct {
		Name   string
		Filter *regexp.Regexp
		Want   string
	}{
		{Name: "without the filter", Want: "INFO: start\nERROR: foo failed\nINFO: done\nERROR: bar failed"},
		{Name: "with the filter", Filter: regexp.MustCompile(`^ERROR`), Want: "ERROR: foo failed\nERROR: bar failed\n"},
		{Name: "no line matches", Filter: regexp.MustCompile(`WARN`), Want: ""},
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			got, err := ReadLog(context.Background(), st, "task/1.log", tc.Filter)
			assertion.MustNoError(t, err)
			assertion.Equal(t, tc.Want, got)
		})
	}

	t.Run("the log is not found", func(t *testing.T) {
		_, err := ReadLog(context.Background(), st, "task/2.log", nil)
		assertion.MustError(t, err)
	})
}

func TestListArtifactPublishedRules(t *testing.T) {
	t.Run("by artifact", func(t *testing.T) {
		t.Parallel()
		ruleDAO := daotest.NewArtifactPublishedRule()
		ruleDAO.RegisterListByArtifact("repo.example.com/app/server", []*database.ArtifactPublishedRule{
			{
				RepositoryId:  1,
				Name:          "server_dev",
				Artifact:      "repo.example.com/app/server",
				Configuration: []byte(`{"artifact":"repo.example.com/app/server","kustomize_image":{"path":"dev/kustomization.yaml","name":"server"}}`),
			},
			{
				RepositoryId:  2,
				Name:          "server",
				Artifact:      "repo.example.com/app/server",
				Configuration: []byte(`{"artifact":"repo.example.com/app/server","replace":{"path":"server.yaml"}}`),
			},
			{
				RepositoryId:  1,
				Name:          "server_config",
				Artifact:      "repo.example.com/app/server",
				Configuration: []byte(`{"artifact":"repo.example.com/app/server","cue_image":{"path":"dev/config.cue","field":"server.image"}}`),
			},
		}, nil)
		repoDAO := daotest.NewSourceRepository()
		repoDAO.RegisterSelect(1, &database.SourceRepository{Id: 1, Name: "ops", CloneUrl: "https://github.com/f110/ops.git"})
		repoDAO.RegisterSelect(2, &database.SourceRepository{Id: 2, Name: "app", CloneUrl: "https://github.com/f110/app.git"})
		s := &apiService{dao: dao.Options{Repository: repoDAO, ArtifactPublishedRule: ruleDAO}}

		res, err := s.ListArtifactPublishedRules(context.Background(), api.RequestListArtifactPublishedRules_builder{Artifact: new("repo.example.com/app/server")}.Build())
		assertion.MustNoError(t, err)
		rules := res.GetRules()
		assertion.MustLen(t, rules, 3)
		assertion.Equal(t, "server_dev", rules[0].GetName())
		assertion.Equal(t, "https://github.com/f110/ops.git", rules[0].GetRepository().GetCloneUrl())
		assertion.Equal(t, "dev/kustomization.yaml", rules[0].GetKustomizeImage().GetPath())
		assertion.Equal(t, "server", rules[0].GetKustomizeImage().GetName())
		assertion.False(t, rules[0].HasReplace())
		assertion.Equal(t, "server", rules[1].GetName())
		assertion.Equal(t, "https://github.com/f110/app.git", rules[1].GetRepository().GetCloneUrl())
		assertion.Equal(t, "server.yaml", rules[1].GetReplace().GetPath())
		assertion.Equal(t, "server_config", rules[2].GetName())
		assertion.Equal(t, "dev/config.cue", rules[2].GetCueImage().GetPath())
		assertion.Equal(t, "server.image", rules[2].GetCueImage().GetField())
	})

	t.Run("without artifact is rejected", func(t *testing.T) {
		t.Parallel()
		s := &apiService{}
		_, err := s.ListArtifactPublishedRules(context.Background(), &api.RequestListArtifactPublishedRules{})
		assertion.Error(t, err)
	})
}

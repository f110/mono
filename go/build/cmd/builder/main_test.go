package builder

import (
	"context"
	"database/sql"
	"testing"
	"time"

	"go.f110.dev/mono/go/build/internal/componentconfig"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/fsm"
	"go.f110.dev/mono/go/git"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
	coordinationv1 "k8s.io/api/coordination/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func TestMain(m *testing.M) {
	logger.Init()
	m.Run()
}

func TestBuildServerConfig(t *testing.T) {
	conf := &componentconfig.Builder{
		GitHub:                      &componentconfig.GitHub{AppID: 12345},
		Dev:                         true,
		LeaderElection:              &componentconfig.LeaderElection{LeaseLockName: "builder", LeaseLockNamespace: "build"},
		Namespace:                   "build",
		UseBazelisk:                 true,
		DefaultBazelVersion:         "7.0.0",
		RemoteCache:                 "grpc://cache:9092",
		TaskCPULimit:                "1000m",
		TaskMemoryLimit:             "4096Mi",
		WithGC:                      true,
		GitDataServiceURL:           "git-data:9000",
		GitDataUpdaterURL:           "git-data-updater:8057",
		ExternalReleasePollInterval: componentconfig.Duration{Duration: time.Hour},
		EventReconcileInterval:      componentconfig.Duration{Duration: 30 * time.Second},
		Vault:                       &componentconfig.Vault{Addr: "https://vault:8200"},
		DashboardURL:                "http://localhost",
		BazelImage:                  "registry.f110.dev/build/bazel",
		SidecarImage:                "registry.f110.dev/build/sidecar",
		BazelMirror:                 &componentconfig.BazelMirror{URL: "https://mirror.example.com"},
		CentralRegistryMirrorURL:    "https://registry.example.com",
		RemoteAsset:                 true,
		PullAlways:                  true,
	}

	c := buildServerConfig(conf)

	assertion.True(t, c.GetDev())
	assertion.True(t, c.GetLeaderElection())
	assertion.Equal(t, c.GetNamespace(), "build")
	assertion.True(t, c.GetUseBazelisk())
	assertion.Equal(t, c.GetDefaultBazelVersion(), "7.0.0")
	assertion.Equal(t, c.GetRemoteCache(), "grpc://cache:9092")
	assertion.Equal(t, c.GetTaskCpuLimit(), "1000m")
	assertion.Equal(t, c.GetTaskMemoryLimit(), "4096Mi")
	assertion.True(t, c.GetGcEnabled())
	assertion.Equal(t, c.GetGitDataServiceUrl(), "git-data:9000")
	assertion.Equal(t, c.GetGitDataUpdaterUrl(), "git-data-updater:8057")
	assertion.Equal(t, c.GetExternalReleasePollInterval(), "1h0m0s")
	assertion.Equal(t, c.GetEventReconcileInterval(), "30s")
	assertion.Equal(t, c.GetGithubAppId(), int64(12345))
	assertion.Equal(t, c.GetVaultAddr(), "https://vault:8200")
	assertion.Equal(t, c.GetDashboardUrl(), "http://localhost")
	assertion.Equal(t, c.GetBazelImage(), "registry.f110.dev/build/bazel")
	assertion.Equal(t, c.GetSidecarImage(), "registry.f110.dev/build/sidecar")
	assertion.Equal(t, c.GetBazelMirrorUrl(), "https://mirror.example.com")
	assertion.Equal(t, c.GetCentralRegistryMirrorUrl(), "https://registry.example.com")
	assertion.True(t, c.GetRemoteAssetApi())
	assertion.True(t, c.GetPullAlways())
}

func TestFormatConfigDuration(t *testing.T) {
	assertion.Equal(t, formatConfigDuration(0), "")
	assertion.Equal(t, formatConfigDuration(-1), "")
	assertion.Equal(t, formatConfigDuration(90*time.Second), "1m30s")
}

func TestGitDataRepositories(t *testing.T) {
	var rows []*database.SourceRepository
	r := newGitDataRepositories(func(_ context.Context) ([]*database.SourceRepository, error) { return rows, nil })

	rows = []*database.SourceRepository{
		{Name: "a", CloneUrl: "https://example.com/a.git"},
		{Name: "a", CloneUrl: "https://example.com/a2.git"},
		{Name: "", CloneUrl: "https://example.com/noname.git"},
		{Name: "noclone"},
	}
	got, err := r.Repositories(t.Context())
	assertion.MustNoError(t, err)
	assertion.Len(t, got, 1)
	assertion.Equal(t, got[0].Name, "a")
	assertion.Equal(t, got[0].URL, "https://example.com/a.git")
	assertion.Equal(t, got[0].Prefix, "a")
	a := got[0]

	rows = []*database.SourceRepository{
		{Name: "a", CloneUrl: "https://example.com/a.git"},
		{Name: "b", CloneUrl: "https://example.com/b.git"},
		{Name: "c", CloneUrl: "https://example.com/c.git"},
	}
	got, err = r.Repositories(t.Context())
	assertion.MustNoError(t, err)
	assertion.Len(t, got, 3)
	assertion.True(t, got[0] == a)
	assertion.Equal(t, got[1].Name, "b")
	assertion.Equal(t, got[2].Name, "c")
	b, c := got[1], got[2]

	rows = []*database.SourceRepository{
		{Name: "b", CloneUrl: "https://example.com/b2.git"},
		{Name: "c", CloneUrl: "https://example.com/c.git"},
	}
	got, err = r.Repositories(t.Context())
	assertion.MustNoError(t, err)
	assertion.Len(t, got, 2)
	assertion.True(t, got[0] != b)
	assertion.Equal(t, got[0].URL, "https://example.com/b2.git")
	assertion.True(t, got[1] == c)
}

func TestProcess_CancelWhileWaiting(t *testing.T) {
	newTestProcess := func(t *testing.T) *process {
		p := newProcess(&componentconfig.Builder{
			GitHub:         &componentconfig.GitHub{},
			LeaderElection: &componentconfig.LeaderElection{LeaseLockName: "builder", LeaseLockNamespace: "default"},
		})
		t.Cleanup(p.cancel)
		return p
	}
	run := func(t *testing.T, fn fsm.StateFunc) {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		var s fsm.State
		var err error
		done := make(chan struct{})
		go func() {
			defer close(done)
			s, err = fn(ctx)
		}()
		select {
		case <-done:
			assertion.MustNoError(t, err)
			assertion.Equal(t, s, fsm.WaitState)
		case <-time.After(5 * time.Second):
			t.Fatal("the state function doesn't return after the context is cancelled")
		}
	}

	t.Run("CheckMigrate", func(t *testing.T) {
		db, err := sql.Open("mysql", "root@tcp(127.0.0.1:1)/build")
		assertion.MustNoError(t, err)
		t.Cleanup(func() { db.Close() })
		p := newTestProcess(t)
		p.dao = dao.NewOptions(db)

		run(t, p.checkMigrate)
	})

	t.Run("LeaderElection", func(t *testing.T) {
		p := newTestProcess(t)
		p.k8sClient = fake.NewClientset(&coordinationv1.Lease{
			ObjectMeta: metav1.ObjectMeta{Name: "builder", Namespace: "default"},
			Spec: coordinationv1.LeaseSpec{
				HolderIdentity:       new("other"),
				LeaseDurationSeconds: new(int32(3600)),
				AcquireTime:          new(metav1.NowMicro()),
				RenewTime:            new(metav1.NowMicro()),
			},
		})

		run(t, p.leaderElection)
	})
}

func TestGitDataUpdater_Run(t *testing.T) {
	t.Run("LostTheLock", func(t *testing.T) {
		u := newGitDataUpdater(&componentconfig.GitDataUpdater{})
		u.updater = git.NewUpdater(nil, nil, git.NewStaticRepositoryProvider(nil), 1).SetInterval(time.Hour)
		u.locker = &fakeLocker{lockDuration: 10 * time.Millisecond}

		_, err := u.run(t.Context())
		assertion.MustError(t, err)
	})

	t.Run("Shutdown", func(t *testing.T) {
		u := newGitDataUpdater(&componentconfig.GitDataUpdater{})
		u.updater = git.NewUpdater(nil, nil, git.NewStaticRepositoryProvider(nil), 1).SetInterval(time.Hour)
		u.locker = &fakeLocker{lockDuration: time.Hour}

		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Millisecond)
		defer cancel()
		s, err := u.run(ctx)
		assertion.MustNoError(t, err)
		assertion.Equal(t, s, fsm.WaitState)
	})
}

type fakeLocker struct {
	lockDuration time.Duration
}

func (l *fakeLocker) Lock(ctx context.Context) (context.Context, error) {
	lockCtx, cancel := context.WithTimeout(ctx, l.lockDuration)
	go func() {
		<-lockCtx.Done()
		cancel()
	}()
	return lockCtx, nil
}

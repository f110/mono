package builder

import (
	"context"
	"database/sql"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/go-sql-driver/mysql"
	"github.com/google/go-github/v85/github"
	"github.com/google/uuid"
	"go.f110.dev/go-memcached/client"
	"go.f110.dev/kubeproto/go/k8sclient"
	"go.f110.dev/protoc-ddl/probe"
	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	k8sleaderelection "k8s.io/client-go/tools/leaderelection"
	"k8s.io/client-go/tools/leaderelection/resourcelock"
	secretstoreclient "sigs.k8s.io/secrets-store-csi-driver/pkg/client/clientset/versioned"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/apiserver"
	"go.f110.dev/mono/go/build/internal/componentconfig"
	"go.f110.dev/mono/go/build/internal/coordinator"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/build/internal/gc"
	"go.f110.dev/mono/go/build/internal/mcp"
	"go.f110.dev/mono/go/build/internal/releasewatcher"
	"go.f110.dev/mono/go/build/internal/watcher"
	"go.f110.dev/mono/go/build/internal/webhook"
	"go.f110.dev/mono/go/cli"
	"go.f110.dev/mono/go/ctxutil"
	_ "go.f110.dev/mono/go/database/querylog"
	"go.f110.dev/mono/go/fsm"
	"go.f110.dev/mono/go/git"
	"go.f110.dev/mono/go/git/api"
	githubutil "go.f110.dev/mono/go/github"
	ghwebhook "go.f110.dev/mono/go/github/webhook"
	"go.f110.dev/mono/go/grpcutil"
	"go.f110.dev/mono/go/http/authproxy"
	"go.f110.dev/mono/go/leaderelection"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/netutil"
	"go.f110.dev/mono/go/storage"
	"go.f110.dev/mono/go/vault"
)

const (
	stateInit fsm.State = iota
	stateCheckMigrate
	stateSetup
	stateStartApiServer
	stateLeaderElection
	stateStartWorker
	stateShutdown
)

const (
	stateGitDataUpdaterInit fsm.State = iota
	stateGitDataUpdaterRun
	stateGitDataUpdaterShutdown
)

const (
	stateGitDataServiceInit fsm.State = iota
	stateGitDataServiceShutdown
)

type process struct {
	FSM    *fsm.FSM
	conf   *componentconfig.Builder
	ctx    context.Context
	cancel context.CancelFunc

	githubClient        *githubutil.GitHubClientFactory
	ghClient            *github.Client
	coreClient          *k8sclient.Set
	k8sClient           kubernetes.Interface
	secretStoreClient   *secretstoreclient.Clientset
	restCfg             *rest.Config
	coreInformerFactory *k8sclient.InformerFactory
	dao                 dao.Options
	storageOpt          storage.S3Options
	bazelMirrorStorage  *storage.S3
	vaultClient         *vault.Client

	bazelBuilder       *coordinator.BazelBuilder
	apiServer          *apiserver.Api
	eventProcessor     *ghwebhook.EventProcessor
	gitDataConn        *grpc.ClientConn
	gitDataClient      gitapi.GitDataClient
	gitDataUpdaterConn *grpc.ClientConn
}

func newProcess(conf *componentconfig.Builder) *process {
	ctx, cancel := ctxutil.WithCancel(context.Background())
	p := &process{ctx: ctx, cancel: cancel, conf: conf, githubClient: newGitHubClientFactory(conf.GitHub)}
	p.FSM = fsm.NewFSM(
		map[fsm.State]fsm.StateFunc{
			stateInit:           p.init,
			stateCheckMigrate:   p.checkMigrate,
			stateSetup:          p.setup,
			stateStartApiServer: p.startApiServer,
			stateLeaderElection: p.leaderElection,
			stateStartWorker:    p.startWorker,
			stateShutdown:       p.shutdown,
		},
		stateInit,
		stateShutdown,
	)
	p.FSM.CloseContext = func() (context.Context, context.CancelFunc) {
		return ctxutil.WithTimeout(context.Background(), 10*time.Second)
	}

	return p
}

func (p *process) init(ctx context.Context) (fsm.State, error) {
	if err := p.githubClient.Init(); err != nil {
		return fsm.Error(err)
	}
	p.ghClient = p.githubClient.REST

	if p.conf.Dev {
		logger.Log.Info("Start without kube-apiserver. All of integrations with kube-apiserver will be disabled.")
	} else {
		cfg, err := clientcmd.BuildConfigFromFlags("", p.conf.Kubeconfig)
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.restCfg = cfg

		kubeClient, err := kubernetes.NewForConfig(cfg)
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.k8sClient = kubeClient
		coreClient, err := k8sclient.NewSet(cfg)
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.coreClient = coreClient
		p.coreInformerFactory = k8sclient.NewInformerFactory(coreClient, k8sclient.NewInformerCache(), p.conf.Namespace, 30*time.Second)

		ssClient, err := secretstoreclient.NewForConfig(cfg)
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.secretStoreClient = ssClient
	}

	conn, err := openDatabase(p.conf.DSN)
	if err != nil {
		return fsm.Error(err)
	}
	p.dao = dao.NewOptions(conn)

	if v := p.conf.Vault; v != nil {
		if v.TokenFile != "" {
			token, err := os.ReadFile(v.TokenFile)
			if err != nil {
				return fsm.Error(xerrors.WithStack(err))
			}
			vc, err := vault.NewClient(v.Addr, string(token))
			if err != nil {
				return fsm.Error(err)
			}
			p.vaultClient = vc
		} else if _, err := os.Stat(v.ServiceAccountTokenFile); err == nil {
			vc, err := vault.NewClientAsK8SServiceAccount(ctx, v.Addr, v.K8sAuthPath, v.K8sAuthRole, v.ServiceAccountTokenFile)
			if err != nil {
				logger.Log.Debug("Can not log in", logger.Verbose(err))
				return fsm.Error(err)
			}
			p.vaultClient = vc
		}
	}

	return fsm.Next(stateCheckMigrate)
}

func (p *process) checkMigrate(ctx context.Context) (fsm.State, error) {
	logger.Log.Debug("Check migration")
	pr := probe.NewProbe(p.dao.RawConnection)
	ticker := time.NewTicker(1 * time.Second)
	timeout := time.After(5 * time.Minute)
Wait:
	for {
		select {
		case <-ticker.C:
			if pr.Ready(ctx, database.SchemaHash) {
				break Wait
			}
		case <-ctx.Done():
			return fsm.Wait()
		case <-timeout:
			return fsm.Error(xerrors.Define("waiting db migration was timed out").WithStack())
		}
	}
	return fsm.Next(stateSetup)
}

func (p *process) setup(_ context.Context) (fsm.State, error) {
	storageOpt, err := p.newS3Options(p.conf.LogStorage)
	if err != nil {
		return fsm.Error(err)
	}
	p.storageOpt = storageOpt

	var bazelMirrorURL string
	p.bazelMirrorStorage = storage.NewS3("", storage.S3Options{PathStyle: true})
	if m := p.conf.BazelMirror; m != nil {
		bazelMirrorURL = m.URL
		opt, err := p.newS3Options(m.Storage)
		if err != nil {
			return fsm.Error(err)
		}
		p.bazelMirrorStorage = storage.NewS3(m.Storage.Bucket, opt)
	}

	var kubernetesOpt coordinator.KubernetesOptions
	if p.coreInformerFactory != nil && p.coreClient != nil {
		batchInformerFactory := k8sclient.NewBatchV1Informer(p.coreInformerFactory.Cache(), p.coreClient.BatchV1, p.conf.Namespace, 30*time.Second)
		coreInformerFactory := k8sclient.NewCoreV1Informer(p.coreInformerFactory.Cache(), p.coreClient.CoreV1, p.conf.Namespace, 30*time.Second)
		kubernetesOpt = coordinator.NewKubernetesOptions(
			batchInformerFactory,
			coreInformerFactory,
			p.coreClient,
			p.secretStoreClient,
			p.restCfg,
			p.conf.TaskCPULimit,
			p.conf.TaskMemoryLimit,
		)
	}
	bazelOpt := coordinator.NewBazelOptions(
		p.conf.RemoteCache,
		p.conf.RemoteAsset,
		p.conf.SidecarImage,
		p.conf.BazelImage,
		p.conf.UseBazelisk,
		p.conf.DefaultBazelVersion,
		bazelMirrorURL,
		p.conf.CentralRegistryMirrorURL,
		p.conf.PullAlways,
		p.conf.GitHub.AppID,
		p.conf.GitHub.InstallationID,
		p.conf.GitHubAppSecretName,
		p.conf.GitDataServiceURL,
		p.conf.CloneFromGitDataService,
		p.conf.ArtifactBuilderAddr,
	)
	c, err := coordinator.NewBazelBuilder(
		p.conf.DashboardURL,
		kubernetesOpt,
		p.dao,
		p.conf.Namespace,
		p.ghClient,
		p.conf.LogStorage.Bucket,
		storageOpt,
		bazelOpt,
		p.vaultClient,
		p.conf.ExcludeNodes,
		p.conf.Dev,
	)
	if err != nil {
		logger.Log.Error("Failed create BazelBuilder", logger.E(err))
		return fsm.Error(xerrors.WithStack(err))
	}
	if p.conf.EmulateJobControl {
		fixtureDir := p.conf.EmulateJobFixtureDir
		if fixtureDir == "" {
			fixtureDir = filepath.Join(os.Getenv("BUILD_WORKSPACE_DIRECTORY"), "go/build/dev/jobresult")
		}
		c.EnableEmulateJobControl(fixtureDir)
		logger.Log.Info("Emulate job control is enabled", slog.String("fixture_dir", fixtureDir))
	}
	p.bazelBuilder = c

	return fsm.Next(stateStartApiServer)
}

// newS3Options returns the options of the object storage. If the endpoint is not specified, the endpoint is found from
// the Service of Kubernetes.
func (p *process) newS3Options(s *componentconfig.ObjectStorage) (storage.S3Options, error) {
	secretAccessKey, err := s.SecretAccessKey()
	if err != nil {
		return storage.S3Options{}, err
	}
	var opt storage.S3Options
	if s.Endpoint != "" {
		opt = storage.NewS3OptionToExternal(s.Endpoint, s.Region, s.AccessKey, secretAccessKey)
	} else {
		opt = storage.NewS3OptionViaService(p.coreClient, s.Service.Name, s.Service.Namespace, s.Service.Port, s.AccessKey, secretAccessKey, p.conf.Dev)
	}
	opt.PathStyle = true
	return opt, nil
}

func (p *process) startApiServer(ctx context.Context) (fsm.State, error) {
	if p.conf.GitDataServiceURL != "" {
		conn, err := grpc.NewClient(p.conf.GitDataServiceURL, grpc.WithTransportCredentials(insecure.NewCredentials()))
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.gitDataConn = conn
		p.gitDataClient = gitapi.NewGitDataClient(conn)
		p.bazelBuilder.GitDataClient(p.gitDataClient)
		logger.Log.Info("Use git-data-service for reading repository data", slog.String("addr", p.conf.GitDataServiceURL))
	}

	// Avoid handing the push reconciler and the API a typed-nil *git.UpdaterClient: that would
	// satisfy the GitSyncer and GitCloner interfaces as a non-nil value and panic when called.
	var gitSyncer webhook.GitSyncer
	var gitCloner apiserver.GitCloner
	if p.conf.GitDataUpdaterURL != "" {
		conn, err := grpc.NewClient(p.conf.GitDataUpdaterURL, grpc.WithTransportCredentials(insecure.NewCredentials()))
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		p.gitDataUpdaterConn = conn
		updaterClient := git.NewUpdaterClient(conn)
		gitSyncer = updaterClient
		gitCloner = updaterClient
		logger.Log.Info("Use git-data updater for syncing the pushed repository", slog.String("addr", p.conf.GitDataUpdaterURL))
	}
	p.eventProcessor = webhook.NewEventProcessor(p.dao, p.ghClient, p.bazelBuilder, gitSyncer, p.gitDataClient, p.conf.EventReconcileInterval.Duration, p.conf.EventMaxProcessingDuration.Duration)

	var artifactRegistry apiserver.ArtifactRegistry
	if p.conf.ArtifactUpload {
		artifactRegistry = apiserver.NewCraneArtifactRegistry(p.conf.ArtifactRegistryInsecure)
	}
	var artifactEventPublisher apiserver.ArtifactEventPublisher
	if p.conf.ArtifactUpload && p.conf.NATS != nil {
		pub, err := apiserver.NewNATSArtifactEventPublisher(p.conf.NATS.URL, p.conf.NATS.StreamName, p.conf.NATS.Subject)
		if err != nil {
			return fsm.Error(err)
		}
		artifactEventPublisher = pub
	}
	var newMCPHandler func(api.APIServer) http.Handler
	if p.conf.PublicKeyURL != "" {
		publicKey, err := authproxy.FetchPublicKey(ctx, p.conf.PublicKeyURL)
		if err != nil {
			return fsm.Error(err)
		}
		newMCPHandler = func(s api.APIServer) http.Handler {
			return mcp.New(s, func(next http.Handler) http.Handler { return authproxy.Authenticate(publicKey, next) })
		}
	} else {
		logger.Log.Info("Skip serving MCP because public_key_url is not specified")
	}
	var bazelMirrorPrefix string
	if p.conf.BazelMirror != nil {
		bazelMirrorPrefix = p.conf.BazelMirror.Prefix
	}
	apiServer, err := apiserver.NewApi(
		p.conf.Addr,
		p.bazelBuilder,
		p.dao,
		p.ghClient,
		p.gitDataClient,
		gitCloner,
		p.bazelMirrorStorage,
		storage.NewS3(p.conf.LogStorage.Bucket, p.storageOpt),
		bazelMirrorPrefix,
		p.eventProcessor,
		buildServerConfig(p.conf),
		artifactRegistry,
		artifactEventPublisher,
		newMCPHandler,
	)
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	p.apiServer = apiServer

	go func() {
		logger.Log.Info("Start API Server", slog.String("addr", p.apiServer.Addr))
		p.apiServer.ListenAndServe()
	}()

	return stateLeaderElection, nil
}

// leaderElection will get the lock.
// Next state: stateStartWorker
func (p *process) leaderElection(ctx context.Context) (fsm.State, error) {
	if p.k8sClient == nil || p.conf.LeaderElection == nil {
		logger.Log.Info("Skip leader election")
		return fsm.Next(stateStartWorker)
	}
	identity := p.conf.ID
	if identity == "" {
		identity = uuid.New().String()
	}

	lock := &resourcelock.LeaseLock{
		LeaseMeta: metav1.ObjectMeta{
			Name:      p.conf.LeaderElection.LeaseLockName,
			Namespace: p.conf.LeaderElection.LeaseLockNamespace,
		},
		Client: p.k8sClient.CoordinationV1(),
		LockConfig: resourcelock.ResourceLockConfig{
			Identity: identity,
		},
	}

	elected := make(chan struct{})
	e, err := k8sleaderelection.NewLeaderElector(k8sleaderelection.LeaderElectionConfig{
		Lock:            lock,
		ReleaseOnCancel: true,
		LeaseDuration:   30 * time.Second,
		RenewDeadline:   15 * time.Second,
		RetryPeriod:     5 * time.Second,
		Callbacks: k8sleaderelection.LeaderCallbacks{
			OnStartedLeading: func(_ context.Context) {
				close(elected)
			},
			OnStoppedLeading: func() {
				p.FSM.Shutdown()
			},
			OnNewLeader: func(_ string) {},
		},
	})
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	go e.Run(p.ctx)

	select {
	case <-elected:
	case <-ctx.Done():
		return fsm.Wait()
	}

	return fsm.Next(stateStartWorker)
}

func (p *process) startWorker(_ context.Context) (fsm.State, error) {
	if p.coreInformerFactory != nil {
		batchInformerFactory := k8sclient.NewBatchV1Informer(p.coreInformerFactory.Cache(), p.coreClient.BatchV1, p.conf.Namespace, 30*time.Second)
		jobWatcher := watcher.NewJobWatcher(batchInformerFactory)

		p.coreInformerFactory.Run(p.ctx)

		go func() {
			logger.Log.Info("Start JobWatcher")
			if err := jobWatcher.Run(p.ctx, 1); err != nil {
				logger.Log.Error("Error occurred at JobWatcher", logger.E(err))
				return
			}
		}()
	}

	if p.conf.WithGC {
		g := gc.NewGC(1*time.Hour, p.dao, p.conf.LogStorage.Bucket, p.storageOpt)
		go func() {
			logger.Log.Info("Start GC")
			g.Start()
		}()
	}

	interval := p.conf.ExternalReleasePollInterval.Duration
	if interval <= 0 {
		interval = 1 * time.Hour
	}
	manager := releasewatcher.NewManager(p.bazelBuilder, p.dao, p.ghClient, nil, interval)
	go manager.Start(p.ctx)

	taskScheduleInterval := p.conf.TaskScheduleInterval.Duration
	if taskScheduleInterval <= 0 {
		taskScheduleInterval = 30 * time.Second
	}
	go p.bazelBuilder.Run(p.ctx, taskScheduleInterval)

	go p.eventProcessor.Run(p.ctx)

	return fsm.Wait()
}

func (p *process) shutdown(ctx context.Context) (fsm.State, error) {
	logger.Log.Info("Shutting down")
	if p.apiServer != nil {
		p.apiServer.Shutdown(ctx)
		logger.Log.Info("Shutdown API Server")
	}
	if p.gitDataConn != nil {
		p.gitDataConn.Close()
	}
	if p.gitDataUpdaterConn != nil {
		p.gitDataUpdaterConn.Close()
	}

	return fsm.Finish()
}

// gitDataRepositories is the git.RepositoryProvider which lists the repositories from the database on every call.
// The repositories which are already known are reused to keep them opened.
type gitDataRepositories struct {
	list func(ctx context.Context) ([]*database.SourceRepository, error)

	mu    sync.Mutex
	repos map[string]*git.RepositoryConfig
}

var _ git.RepositoryProvider = &gitDataRepositories{}

func newGitDataRepositories(list func(ctx context.Context) ([]*database.SourceRepository, error)) *gitDataRepositories {
	return &gitDataRepositories{list: list, repos: make(map[string]*git.RepositoryConfig)}
}

func (r *gitDataRepositories) Repositories(ctx context.Context) ([]*git.RepositoryConfig, error) {
	rows, err := r.list(ctx)
	if err != nil {
		return nil, err
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	repos := make(map[string]*git.RepositoryConfig, len(rows))
	out := make([]*git.RepositoryConfig, 0, len(rows))
	for _, v := range rows {
		if v.CloneUrl == "" || v.Name == "" {
			continue
		}
		if _, ok := repos[v.Name]; ok {
			logger.Log.Warn("Skip duplicate repository name for git-data-service", slog.String("name", v.Name))
			continue
		}
		repo, ok := r.repos[v.Name]
		if !ok || repo.URL != v.CloneUrl {
			repo = &git.RepositoryConfig{Name: v.Name, URL: v.CloneUrl, Prefix: v.Name}
		}
		repos[v.Name] = repo
		out = append(out, repo)
	}
	r.repos = repos
	return out, nil
}

// gitDataUpdater updates the repositories in the database periodically and serves Sync and Clone of the updater via gRPC.
// The gRPC server is started after acquiring the lock so that only the leader accepts the requests.
// The process exits when it loses the lock so that the lock is acquired again by the restarted process.
type gitDataUpdater struct {
	FSM  *fsm.FSM
	conf *componentconfig.GitDataUpdater

	grpcServer *grpc.Server
	updater    *git.Updater
	locker     leaderelection.Locker
	packCache  *git.PackfileCache
}

func newGitDataUpdater(conf *componentconfig.GitDataUpdater) *gitDataUpdater {
	u := &gitDataUpdater{conf: conf}
	u.FSM = fsm.NewFSM(
		map[fsm.State]fsm.StateFunc{
			stateGitDataUpdaterInit:     u.init,
			stateGitDataUpdaterRun:      u.run,
			stateGitDataUpdaterShutdown: u.shutdown,
		},
		stateGitDataUpdaterInit,
		stateGitDataUpdaterShutdown,
	)
	u.FSM.CloseContext = func() (context.Context, context.CancelFunc) {
		return ctxutil.WithTimeout(context.Background(), 10*time.Second)
	}

	return u
}

func (u *gitDataUpdater) init(ctx context.Context) (fsm.State, error) {
	if u.conf.RefreshInterval.Duration <= 0 {
		return fsm.Error(xerrors.Define("refresh_interval must be positive").WithStack())
	}
	githubClient := newGitHubClientFactory(u.conf.GitHub)
	if err := githubClient.Init(); err != nil {
		return fsm.Error(err)
	}
	conn, err := openDatabase(u.conf.DSN)
	if err != nil {
		return fsm.Error(err)
	}
	d := dao.NewOptions(conn)
	u.packCache = newPackfileCache(u.conf.PackfileCache)
	backend, storageClient, err := newGitDataBackend(ctx, u.conf.GitData, u.packCache)
	if err != nil {
		return fsm.Error(err)
	}

	repositoryProvider := newGitDataRepositories(func(ctx context.Context) ([]*database.SourceRepository, error) {
		rows, err := d.Repository.ListAll(ctx)
		return rows, xerrors.WithStack(err)
	})
	u.updater = git.NewUpdater(backend, githubClient.TokenProvider, repositoryProvider, u.conf.RefreshWorkers).
		SetInterval(u.conf.RefreshInterval.Duration).
		SetTimeout(u.conf.RefreshTimeout.Duration).
		SetInitTimeout(u.conf.GitData.RepositoryInitTimeout.Duration).
		SetRepackInterval(u.conf.RepackInterval.Duration)
	if b, ok := backend.(*git.DatabaseBackend); ok {
		cfg, err := mysql.ParseDSN(u.conf.GitData.DSN)
		if err != nil {
			return fsm.Error(xerrors.WithStack(err))
		}
		u.locker = leaderelection.NewMySQL(b.Conn, "git-data-updater:"+cfg.DBName)
	} else if u.conf.LockFilePath != "" {
		l, err := leaderelection.NewObjectStorage(storageClient, u.conf.LockFilePath)
		if err != nil {
			return fsm.Error(err)
		}
		u.locker = l
	}

	return fsm.Next(stateGitDataUpdaterRun)
}

func (u *gitDataUpdater) run(ctx context.Context) (fsm.State, error) {
	updaterCtx := ctx
	if u.locker != nil {
		lockCtx, err := u.locker.Lock(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return fsm.Wait()
			}
			return fsm.Error(err)
		}
		updaterCtx = lockCtx
	}

	grpcServer := grpc.NewServer(grpc.ChainUnaryInterceptor(grpcutil.WithServerLogging()))
	gitapi.RegisterGitDataUpdaterServer(grpcServer, git.NewUpdaterService(u.updater))
	healthSvc := health.NewServer()
	healthSvc.SetServingStatus("git-data-updater", healthpb.HealthCheckResponse_SERVING)
	healthpb.RegisterHealthServer(grpcServer, healthSvc)
	u.grpcServer = grpcServer
	lis, err := net.Listen("tcp", u.conf.Listen)
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	logger.Log.Info("Start git-data updater", slog.String("addr", u.conf.Listen))
	go func() {
		if err := grpcServer.Serve(lis); err != nil {
			logger.Log.Error("git-data updater returns error", logger.E(err))
		}
	}()
	u.updater.Run(updaterCtx)
	if ctx.Err() != nil {
		return fsm.Wait()
	}
	return fsm.Error(xerrors.Define("lost the lock").WithStack())
}

func (u *gitDataUpdater) shutdown(_ context.Context) (fsm.State, error) {
	if u.grpcServer != nil {
		u.grpcServer.GracefulStop()
		logger.Log.Info("Shutdown git-data updater")
	}
	if u.packCache != nil {
		u.packCache.Close()
	}
	return fsm.Finish()
}

// gitDataService serves git-data-service for the repositories which are registered to the database.
// The repositories are listed from the database on every call so that the added repository is served without restarting.
type gitDataService struct {
	FSM  *fsm.FSM
	conf *componentconfig.GitDataService

	grpcServer *grpc.Server
	packCache  *git.PackfileCache
}

func newGitDataService(conf *componentconfig.GitDataService) *gitDataService {
	s := &gitDataService{conf: conf}
	s.FSM = fsm.NewFSM(
		map[fsm.State]fsm.StateFunc{
			stateGitDataServiceInit:     s.init,
			stateGitDataServiceShutdown: s.shutdown,
		},
		stateGitDataServiceInit,
		stateGitDataServiceShutdown,
	)
	s.FSM.CloseContext = func() (context.Context, context.CancelFunc) {
		return ctxutil.WithTimeout(context.Background(), 10*time.Second)
	}

	return s
}

func (s *gitDataService) init(ctx context.Context) (fsm.State, error) {
	githubClient := newGitHubClientFactory(s.conf.GitHub)
	if err := githubClient.Init(); err != nil {
		return fsm.Error(err)
	}
	conn, err := openDatabase(s.conf.DSN)
	if err != nil {
		return fsm.Error(err)
	}
	d := dao.NewOptions(conn)
	s.packCache = newPackfileCache(s.conf.PackfileCache)
	backend, _, err := newGitDataBackend(ctx, s.conf.GitData, s.packCache)
	if err != nil {
		return fsm.Error(err)
	}
	if b, ok := backend.(*git.DatabaseBackend); ok {
		b.DisableClone = true
	}

	repositoryProvider := newGitDataRepositories(func(ctx context.Context) ([]*database.SourceRepository, error) {
		rows, err := d.Repository.ListAll(ctx)
		return rows, xerrors.WithStack(err)
	})
	service, err := git.NewDataService(backend, githubClient.TokenProvider, repositoryProvider)
	if err != nil {
		return fsm.Error(err)
	}
	service.SetInitTimeout(s.conf.GitData.RepositoryInitTimeout.Duration)
	grpcServer := grpc.NewServer(grpc.ChainUnaryInterceptor(grpcutil.WithServerLogging()))
	gitapi.RegisterGitDataServer(grpcServer, service)
	healthSvc := health.NewServer()
	healthSvc.SetServingStatus("git-data", healthpb.HealthCheckResponse_SERVING)
	healthpb.RegisterHealthServer(grpcServer, healthSvc)
	s.grpcServer = grpcServer

	lis, err := net.Listen("tcp", s.conf.Listen)
	if err != nil {
		return fsm.Error(xerrors.WithStack(err))
	}
	logger.Log.Info("Start git-data-service", slog.String("addr", s.conf.Listen))
	go func() {
		if err := grpcServer.Serve(lis); err != nil {
			logger.Log.Error("git-data-service returns error", logger.E(err))
		}
	}()

	return fsm.Wait()
}

func (s *gitDataService) shutdown(_ context.Context) (fsm.State, error) {
	if s.grpcServer != nil {
		s.grpcServer.GracefulStop()
		logger.Log.Info("Shutdown git-data-service")
	}
	if s.packCache != nil {
		s.packCache.Close()
	}
	return fsm.Finish()
}

// buildServerConfig converts the configuration into a curated, human-meaningful
// view shown on the info page. Secrets (credentials, tokens, DSN) are intentionally
// excluded. Durations are formatted to strings; a zero duration becomes an empty
// string so the frontend can render it as disabled/unset.
func buildServerConfig(conf *componentconfig.Builder) *api.ServerConfig {
	var vaultAddr, bazelMirrorURL string
	if conf.Vault != nil {
		vaultAddr = conf.Vault.Addr
	}
	if conf.BazelMirror != nil {
		bazelMirrorURL = conf.BazelMirror.URL
	}
	return api.ServerConfig_builder{
		Dev:                         new(conf.Dev),
		EmulateJobControl:           new(conf.EmulateJobControl),
		LeaderElection:              new(conf.LeaderElection != nil),
		Namespace:                   new(conf.Namespace),
		UseBazelisk:                 new(conf.UseBazelisk),
		DefaultBazelVersion:         new(conf.DefaultBazelVersion),
		RemoteCache:                 new(conf.RemoteCache),
		TaskCpuLimit:                new(conf.TaskCPULimit),
		TaskMemoryLimit:             new(conf.TaskMemoryLimit),
		GcEnabled:                   new(conf.WithGC),
		GitDataServiceUrl:           new(conf.GitDataServiceURL),
		GitDataUpdaterUrl:           new(conf.GitDataUpdaterURL),
		ExternalReleasePollInterval: new(formatConfigDuration(conf.ExternalReleasePollInterval.Duration)),
		EventReconcileInterval:      new(formatConfigDuration(conf.EventReconcileInterval.Duration)),
		GithubAppId:                 new(conf.GitHub.AppID),
		GithubInstallationId:        new(conf.GitHub.InstallationID),
		GithubAppSecretName:         new(conf.GitHubAppSecretName),
		VaultAddr:                   new(vaultAddr),
		DashboardUrl:                new(conf.DashboardURL),
		BazelImage:                  new(conf.BazelImage),
		SidecarImage:                new(conf.SidecarImage),
		BazelMirrorUrl:              new(bazelMirrorURL),
		CentralRegistryMirrorUrl:    new(conf.CentralRegistryMirrorURL),
		RemoteAssetApi:              new(conf.RemoteAsset),
		PullAlways:                  new(conf.PullAlways),
	}.Build()
}

func formatConfigDuration(d time.Duration) string {
	if d <= 0 {
		return ""
	}
	return d.String()
}

func AddCommand(rootCmd *cli.Command) {
	var confPath string
	cmd := &cli.Command{
		Use: "builder",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := componentconfig.ReadBuilder(confPath)
			if err != nil {
				return err
			}
			return newProcess(conf).FSM.LoopContext(ctx)
		},
	}
	cmd.Flags().String("config", "Path of the configuration file").Var(&confPath).Required()

	rootCmd.AddCommand(cmd)
}

func AddGitDataUpdaterCommand(rootCmd *cli.Command) {
	var confPath string
	cmd := &cli.Command{
		Use:   "git-data-updater",
		Short: "Update the repositories of git-data-service which are registered to the database",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := componentconfig.ReadGitDataUpdater(confPath)
			if err != nil {
				return err
			}
			return newGitDataUpdater(conf).FSM.LoopContext(ctx)
		},
	}
	cmd.Flags().String("config", "Path of the configuration file").Var(&confPath).Required()

	rootCmd.AddCommand(cmd)
}

func AddGitDataServiceCommand(rootCmd *cli.Command) {
	var confPath string
	cmd := &cli.Command{
		Use:   "git-data-service",
		Short: "Serve git-data-service for the repositories which are registered to the database",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := componentconfig.ReadGitDataService(confPath)
			if err != nil {
				return err
			}
			return newGitDataService(conf).FSM.LoopContext(ctx)
		},
	}
	cmd.Flags().String("config", "Path of the configuration file").Var(&confPath).Required()

	rootCmd.AddCommand(cmd)
}

// openDatabase opens the connection of the database with the parameters which dao requires.
func openDatabase(dsn string) (*sql.DB, error) {
	parsedDSN, err := mysql.ParseDSN(dsn)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	parsedDSN.ParseTime = true
	loc, err := time.LoadLocation("Local")
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	parsedDSN.Loc = loc
	dsn = parsedDSN.FormatDSN()

	logger.Log.Debug("Open sql connection", slog.String("dsn", dsn))
	conn, err := sql.Open("querylog", dsn)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return conn, nil
}

func newGitHubClientFactory(conf *componentconfig.GitHub) *githubutil.GitHubClientFactory {
	f := githubutil.NewGitHubClientFactory("", true)
	f.AppID = conf.AppID
	f.InstallationID = conf.InstallationID
	f.PrivateKeyFile = conf.PrivateKeyFile
	return f
}

// newPackfileCache returns nil if the cache is disabled.
func newPackfileCache(conf *componentconfig.PackfileCache) *git.PackfileCache {
	if conf.Size <= 0 {
		return nil
	}
	return git.NewPackfileCache(conf.TTL.Duration, conf.SweepInterval.Duration, conf.Size)
}

// newGitDataBackend creates the backend of git-data-service.
// If dsn is set, the backend uses the database. Otherwise, it uses the object storage and also returns the client of the object storage.
func newGitDataBackend(ctx context.Context, conf *componentconfig.GitDataBackend, packCache *git.PackfileCache) (git.Backend, *storage.S3, error) {
	if conf.DSN != "" {
		conn, err := git.OpenDatabase(ctx, conf.DSN, 5*time.Minute)
		if err != nil {
			return nil, nil, err
		}
		return &git.DatabaseBackend{Conn: conn, DisableObjectCache: conf.DisableObjectCache}, nil, nil
	}
	if conf.Storage == nil {
		return nil, nil, xerrors.Define("git_data.dsn or git_data.storage is required").WithStack()
	}

	secretAccessKey, err := conf.Storage.SecretAccessKey()
	if err != nil {
		return nil, nil, err
	}
	storageOpt := storage.NewS3OptionToExternal(conf.Storage.Endpoint, conf.Storage.Region, conf.Storage.AccessKey, secretAccessKey)
	storageOpt.PathStyle = true
	storageOpt.CACertFile = conf.Storage.CAFile
	storageClient := storage.NewS3(conf.Storage.Bucket, storageOpt)

	var cachePool *client.SinglePool
	if conf.MemcachedEndpoint != "" {
		if err := netutil.WaitListen(conf.MemcachedEndpoint, 5*time.Minute); err != nil {
			return nil, nil, xerrors.WithStack(err)
		}
		cacheServer, err := client.NewServerWithMetaProtocol(ctx, "cache-1", "tcp", conf.MemcachedEndpoint)
		if err != nil {
			return nil, nil, xerrors.WithStack(err)
		}
		cachePool, err = client.NewSinglePool(cacheServer)
		if err != nil {
			return nil, nil, xerrors.WithStack(err)
		}
	}

	return &git.ObjectStorageBackend{
		Client:                 storageClient,
		CachePool:              cachePool,
		PackCache:              packCache,
		DisableInflatePackFile: conf.DisableInflatePack,
	}, storageClient, nil
}

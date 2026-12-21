package apiserver

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"path/filepath"
	"sort"
	"strings"

	"github.com/Masterminds/semver/v3"
	"github.com/google/go-github/v85/github"
	"go.f110.dev/protoc-ddl/probe"
	"google.golang.org/grpc"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/config"
	"go.f110.dev/mono/go/build/internal/database"
	"go.f110.dev/mono/go/build/internal/database/dao"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/grpcutil"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/storage"
)

const (
	BuildConfigurationFile = "build.star"
	BazelVersionFile       = ".bazelversion"
)

// Builder is the interface used by the gRPC apiService (ForceStop, etc.).
// The webhook ingestion path no longer depends on this — that flow lives in
// the eventbus package.
type Builder interface {
	Build(ctx context.Context, repo *database.SourceRepository, job *config.JobV2, revision, bazelVersion, command string, targets, platforms []string, via string, isMainBranch bool) ([]*database.Task, error)
	ForceStop(ctx context.Context, taskId int32) error
	CompleteTask(ctx context.Context, taskId int32, success bool) error
}

// GitCloner requests git-data-updater to clone the added repository. *git.UpdaterClient implements it.
type GitCloner interface {
	Clone(ctx context.Context, url string) error
}

type Api struct {
	*http.Server

	dao               dao.Options
	stClient          *storage.S3
	bazelMirrorPrefix string

	webhookHandler http.Handler
}

// NewApi wires the HTTP/gRPC mux. The webhook endpoint is served by webhookHandler. When newMCPHandler is not nil, MCP is
// served at /mcp by the handler which newMCPHandler returns for the API service.
func NewApi(addr string, builder Builder, dao dao.Options, ghClient *github.Client, gitDataClient gitapi.GitDataClient, gitCloner GitCloner, stClient, logStorage *storage.S3, bazelMirrorPrefix string, webhookHandler http.Handler, serverConfig *api.ServerConfig, artifactRegistry ArtifactRegistry, artifactEventPublisher ArtifactEventPublisher, newMCPHandler func(api.APIServer) http.Handler) (*Api, error) {
	a := &Api{
		dao:               dao,
		stClient:          stClient,
		bazelMirrorPrefix: bazelMirrorPrefix,
		webhookHandler:    webhookHandler,
	}
	mux := http.NewServeMux()
	mux.Handle("/favicon.ico", http.NotFoundHandler())
	mux.HandleFunc("/liveness", a.handleLiveness)
	mux.HandleFunc("/readiness", a.handleReadiness)
	mux.Handle("/webhook", a.webhookHandler)

	bs := newAPIService(builder, dao, ghClient, gitDataClient, gitCloner, stClient, logStorage, bazelMirrorPrefix, serverConfig, artifactRegistry, artifactEventPublisher)
	grpcServer := grpc.NewServer(grpc.ChainUnaryInterceptor(grpcutil.WithServerLogging()))
	api.RegisterAPIServer(grpcServer, bs)
	if newMCPHandler != nil {
		mux.Handle("/mcp", newMCPHandler(bs))
	}
	s := &http.Server{
		Addr: addr,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			if req.ProtoMajor == 2 && strings.HasPrefix(
				req.Header.Get("Content-Type"), "application/grpc") {
				grpcServer.ServeHTTP(w, req)
			} else {
				mux.ServeHTTP(w, req)
			}
		}),
		Protocols: new(http.Protocols),
	}
	s.Protocols.SetHTTP1(true)
	s.Protocols.SetHTTP2(true)
	s.Protocols.SetUnencryptedHTTP2(true)
	a.Server = s

	return a, nil
}

type ReadinessResponse struct {
	Versions []string `json:"versions"`
}

func (a *Api) handleReadiness(w http.ResponseWriter, req *http.Request) {
	p := probe.NewProbe(a.dao.RawConnection)
	if !p.Ready(req.Context(), database.SchemaHash) {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	objs, err := a.stClient.List(req.Context(), a.bazelMirrorPrefix)
	if err != nil {
		logger.Log.Error("Failed to get the list of the file from the object storage", logger.E(err), slog.String("prefix", a.bazelMirrorPrefix))
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	var versions semver.Collection
	for _, v := range objs {
		name := filepath.Base(v.Name)
		if !strings.HasPrefix(name, "bazel-") {
			continue
		}
		ver := name[6:]
		ver = ver[:strings.Index(ver, "-")]
		if v, err := semver.NewVersion(ver); err != nil {
			continue
		} else {
			versions = append(versions, v)
		}
	}
	versions = enumerable.Uniq(versions, func(t *semver.Version) string { return t.String() })
	sort.Sort(versions)

	res := &ReadinessResponse{Versions: enumerable.Map(versions, func(t *semver.Version) string { return t.String() })}
	if err := json.NewEncoder(w).Encode(res); err != nil {
		logger.Log.Error("Failed to encode to json", logger.E(err))
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
}

func (*Api) handleLiveness(_ http.ResponseWriter, _ *http.Request) {}

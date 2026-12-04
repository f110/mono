// Package componentconfig provides the configuration files of the components of Build.
// The configuration file is written in CUE and validated by the schema of the component.
// The secrets are not written in the configuration file. The configuration file has the paths of the files which contain
// the secrets, and the component reads them at startup.
package componentconfig

import (
	_ "embed"
	"os"
	"strings"
	"time"

	"cuelang.org/go/cue"
	"cuelang.org/go/cue/cuecontext"
	"go.f110.dev/xerrors"
)

//go:embed schema.cue
var schema []byte

type Builder struct {
	ID                          string          `json:"id"`
	DSN                         string          `json:"dsn"`
	Addr                        string          `json:"addr"`
	Namespace                   string          `json:"namespace"`
	DashboardURL                string          `json:"dashboard_url"`
	Dev                         bool            `json:"dev"`
	Kubeconfig                  string          `json:"kubeconfig"`
	EmulateJobControl           bool            `json:"emulate_job_control"`
	EmulateJobFixtureDir        string          `json:"emulate_job_fixture_dir"`
	LeaderElection              *LeaderElection `json:"leader_election"`
	GitHub                      *GitHub         `json:"github"`
	GitHubAppSecretName         string          `json:"github_app_secret_name"`
	LogStorage                  *ObjectStorage  `json:"log_storage"`
	Vault                       *Vault          `json:"vault"`
	BazelImage                  string          `json:"bazel_image"`
	UseBazelisk                 bool            `json:"use_bazelisk"`
	DefaultBazelVersion         string          `json:"default_bazel_version"`
	RemoteCache                 string          `json:"remote_cache"`
	RemoteAsset                 bool            `json:"remote_asset"`
	PullAlways                  bool            `json:"pull_always"`
	BazelMirror                 *BazelMirror    `json:"bazel_mirror"`
	CentralRegistryMirrorURL    string          `json:"central_registry_mirror_url"`
	SidecarImage                string          `json:"sidecar_image"`
	TaskCPULimit                string          `json:"task_cpu_limit"`
	TaskMemoryLimit             string          `json:"task_memory_limit"`
	ExcludeNodes                []string        `json:"exclude_nodes"`
	ArtifactUpload              bool            `json:"artifact_upload"`
	ArtifactRegistryInsecure    bool            `json:"artifact_registry_insecure"`
	ArtifactBuilderAddr         string          `json:"artifact_builder_addr"`
	NATS                        *NATS           `json:"nats"`
	PublicKeyURL                string          `json:"public_key_url"`
	WithGC                      bool            `json:"with_gc"`
	ExternalReleasePollInterval Duration        `json:"external_release_poll_interval"`
	EventReconcileInterval      Duration        `json:"event_reconcile_interval"`
	EventMaxProcessingDuration  Duration        `json:"event_max_processing_duration"`
	TaskScheduleInterval        Duration        `json:"task_schedule_interval"`
	GitDataServiceURL           string          `json:"git_data_service_url"`
	GitDataUpdaterURL           string          `json:"git_data_updater_url"`
	CloneFromGitDataService     bool            `json:"clone_from_git_data_service"`
}

// ReadBuilder reads the configuration file of builder.
func ReadBuilder(path string) (*Builder, error) {
	conf := &Builder{}
	if err := read(path, "#Builder", conf); err != nil {
		return nil, err
	}
	return conf, nil
}

type GitDataService struct {
	DSN           string          `json:"dsn"`
	Listen        string          `json:"listen"`
	GitHub        *GitHub         `json:"github"`
	GitData       *GitDataBackend `json:"git_data"`
	PackfileCache *PackfileCache  `json:"packfile_cache"`
}

// ReadGitDataService reads the configuration file of git-data-service.
func ReadGitDataService(path string) (*GitDataService, error) {
	conf := &GitDataService{}
	if err := read(path, "#GitDataService", conf); err != nil {
		return nil, err
	}
	return conf, nil
}

type GitDataUpdater struct {
	DSN             string          `json:"dsn"`
	Listen          string          `json:"listen"`
	GitHub          *GitHub         `json:"github"`
	GitData         *GitDataBackend `json:"git_data"`
	PackfileCache   *PackfileCache  `json:"packfile_cache"`
	LockFilePath    string          `json:"lock_file_path"`
	RefreshInterval Duration        `json:"refresh_interval"`
	RefreshTimeout  Duration        `json:"refresh_timeout"`
	RefreshWorkers  int             `json:"refresh_workers"`
	RepackInterval  Duration        `json:"repack_interval"`
}

// ReadGitDataUpdater reads the configuration file of git-data-updater.
func ReadGitDataUpdater(path string) (*GitDataUpdater, error) {
	conf := &GitDataUpdater{}
	if err := read(path, "#GitDataUpdater", conf); err != nil {
		return nil, err
	}
	return conf, nil
}

type BFF struct {
	Addr              string         `json:"addr"`
	API               string         `json:"api"`
	GitDataServiceURL string         `json:"git_data_service_url"`
	LogStorage        *ObjectStorage `json:"log_storage"`
	Assets            string         `json:"assets"`
}

// ReadBFF reads the configuration file of bff.
func ReadBFF(path string) (*BFF, error) {
	conf := &BFF{}
	if err := read(path, "#BFF", conf); err != nil {
		return nil, err
	}
	return conf, nil
}

type ArtifactUpdater struct {
	AuthorName               string  `json:"author_name"`
	AuthorEmail              string  `json:"author_email"`
	NATS                     *NATS   `json:"nats"`
	BuildAPI                 string  `json:"build_api"`
	GitHub                   *GitHub `json:"github"`
	ArtifactRegistryInsecure bool    `json:"artifact_registry_insecure"`
}

// ReadArtifactUpdater reads the configuration file of artifact-updater.
func ReadArtifactUpdater(path string) (*ArtifactUpdater, error) {
	conf := &ArtifactUpdater{}
	if err := read(path, "#ArtifactUpdater", conf); err != nil {
		return nil, err
	}
	return conf, nil
}

type LeaderElection struct {
	LeaseLockName      string `json:"lease_lock_name"`
	LeaseLockNamespace string `json:"lease_lock_namespace"`
}

type GitHub struct {
	AppID          int64  `json:"app_id"`
	InstallationID int64  `json:"installation_id"`
	PrivateKeyFile string `json:"private_key_file"`
}

type ObjectStorage struct {
	Endpoint            string                `json:"endpoint"`
	Service             *ObjectStorageService `json:"service"`
	Region              string                `json:"region"`
	Bucket              string                `json:"bucket"`
	AccessKey           string                `json:"access_key"`
	SecretAccessKeyFile string                `json:"secret_access_key_file"`
	CAFile              string                `json:"ca_file"`
}

// SecretAccessKey reads the secret access key from SecretAccessKeyFile. If SecretAccessKeyFile is empty, it returns
// the empty string.
func (s *ObjectStorage) SecretAccessKey() (string, error) {
	if s.SecretAccessKeyFile == "" {
		return "", nil
	}
	b, err := os.ReadFile(s.SecretAccessKeyFile)
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	return strings.TrimSpace(string(b)), nil
}

// ObjectStorageService is the Service of Kubernetes for the object storage. The endpoint is found from kube-apiserver.
type ObjectStorageService struct {
	Name      string `json:"name"`
	Namespace string `json:"namespace"`
	Port      int    `json:"port"`
}

type Vault struct {
	Addr                    string `json:"addr"`
	TokenFile               string `json:"token_file"`
	ServiceAccountTokenFile string `json:"service_account_token_file"`
	K8sAuthPath             string `json:"k8s_auth_path"`
	K8sAuthRole             string `json:"k8s_auth_role"`
}

type BazelMirror struct {
	URL     string         `json:"url"`
	Storage *ObjectStorage `json:"storage"`
	Prefix  string         `json:"prefix"`
}

type NATS struct {
	URL          string `json:"url"`
	StreamName   string `json:"stream_name"`
	Subject      string `json:"subject"`
	ConsumerName string `json:"consumer_name"`
}

type GitDataBackend struct {
	DSN                   string         `json:"dsn"`
	DisableObjectCache    bool           `json:"disable_object_cache"`
	Storage               *ObjectStorage `json:"storage"`
	MemcachedEndpoint     string         `json:"memcached_endpoint"`
	DisableInflatePack    bool           `json:"disable_inflate_pack"`
	RepositoryInitTimeout Duration       `json:"repository_init_timeout"`
}

type PackfileCache struct {
	Size          int64    `json:"size"`
	TTL           Duration `json:"ttl"`
	SweepInterval Duration `json:"sweep_interval"`
}

// Duration is time.Duration which is written as the string of time.ParseDuration in the configuration file.
type Duration struct {
	time.Duration
}

func (d *Duration) UnmarshalText(b []byte) error {
	v, err := time.ParseDuration(string(b))
	if err != nil {
		return xerrors.WithStack(err)
	}
	d.Duration = v
	return nil
}

// read reads the configuration file of path, validates it by the definition of the schema and decodes it into conf.
func read(path, definition string, conf any) error {
	buf, err := os.ReadFile(path)
	if err != nil {
		return xerrors.WithStack(err)
	}
	cueCtx := cuecontext.New()
	s := cueCtx.CompileBytes(schema)
	if s.Err() != nil {
		return xerrors.WithStack(s.Err())
	}
	v := cueCtx.CompileBytes(buf)
	if v.Err() != nil {
		return xerrors.WithStack(v.Err())
	}
	v = s.LookupPath(cue.MakePath(cue.Def(definition))).Unify(v)
	if err := v.Validate(cue.Concrete(true)); err != nil {
		return xerrors.WithStack(err)
	}
	if err := v.Decode(conf); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

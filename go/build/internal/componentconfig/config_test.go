package componentconfig

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.f110.dev/mono/go/testing/assertion"
)

func TestReadBuilder(t *testing.T) {
	t.Run("Default", func(t *testing.T) {
		conf, err := ReadBuilder(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: service: {
	name:      "minio"
	namespace: "storage"
}
`))
		assertion.MustNoError(t, err)
		assertion.Equal(t, conf.DSN, "build:build@tcp(localhost:3306)/build")
		assertion.Equal(t, conf.Addr, "127.0.0.1:8081")
		assertion.Equal(t, conf.GitHub.AppID, int64(1))
		assertion.Equal(t, conf.GitHub.InstallationID, int64(2))
		assertion.Equal(t, conf.LogStorage.Bucket, "logs")
		assertion.Equal(t, conf.LogStorage.Service.Port, 8080)
		assertion.Equal(t, conf.SidecarImage, "registry.f110.dev/build/sidecar")
		assertion.Equal(t, conf.TaskScheduleInterval.Duration, 30*time.Second)
		assertion.Equal(t, conf.ExternalReleasePollInterval.Duration, time.Hour)
		assertion.True(t, conf.LeaderElection == nil)
		assertion.True(t, conf.Vault == nil)
		assertion.True(t, conf.NATS == nil)
	})

	t.Run("Override", func(t *testing.T) {
		conf, err := ReadBuilder(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: {
	endpoint: "http://127.0.0.1:9000"
	bucket:   "build-logs"
}
leader_election: {
	lease_lock_name:      "builder"
	lease_lock_namespace: "build"
}
sidecar_image:          "registry.f110.dev/build/sidecar@sha256:0123"
task_schedule_interval: "1m30s"
exclude_nodes: ["node1"]
nats: url: "nats://localhost:4222"
`))
		assertion.MustNoError(t, err)
		assertion.Equal(t, conf.LogStorage.Endpoint, "http://127.0.0.1:9000")
		assertion.Equal(t, conf.LogStorage.Bucket, "build-logs")
		assertion.Equal(t, conf.LeaderElection.LeaseLockName, "builder")
		assertion.Equal(t, conf.SidecarImage, "registry.f110.dev/build/sidecar@sha256:0123")
		assertion.Equal(t, conf.TaskScheduleInterval.Duration, 90*time.Second)
		assertion.Equal(t, conf.ExcludeNodes, []string{"node1"})
		assertion.Equal(t, conf.NATS.StreamName, "build")
		assertion.Equal(t, conf.NATS.Subject, "artifact.published")
	})

	t.Run("UnknownField", func(t *testing.T) {
		_, err := ReadBuilder(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: endpoint: "http://127.0.0.1:9000"
unknown: "value"
`))
		assertion.MustError(t, err)
	})

	t.Run("MissingRequiredField", func(t *testing.T) {
		_, err := ReadBuilder(writeFile(t, `
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: endpoint: "http://127.0.0.1:9000"
`))
		assertion.MustError(t, err)
	})

	t.Run("BothEndpointAndService", func(t *testing.T) {
		_, err := ReadBuilder(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: {
	endpoint: "http://127.0.0.1:9000"
	service: {
		name:      "minio"
		namespace: "storage"
	}
}
`))
		assertion.MustError(t, err)
	})

	t.Run("InvalidDuration", func(t *testing.T) {
		_, err := ReadBuilder(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
log_storage: endpoint: "http://127.0.0.1:9000"
task_schedule_interval: "30"
`))
		assertion.MustError(t, err)
	})
}

func TestReadGitDataUpdater(t *testing.T) {
	conf, err := ReadGitDataUpdater(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
git_data: dsn: "build:build@tcp(localhost:3306)/git_data"
refresh_interval: "1h"
`))
	assertion.MustNoError(t, err)
	assertion.Equal(t, conf.Listen, ":8057")
	assertion.Equal(t, conf.GitData.DSN, "build:build@tcp(localhost:3306)/git_data")
	assertion.Equal(t, conf.GitData.RepositoryInitTimeout.Duration, 5*time.Minute)
	assertion.Equal(t, conf.PackfileCache.Size, int64(256*1024*1024))
	assertion.Equal(t, conf.PackfileCache.TTL.Duration, time.Hour)
	assertion.Equal(t, conf.RefreshInterval.Duration, time.Hour)
	assertion.Equal(t, conf.RefreshTimeout.Duration, time.Minute)
	assertion.Equal(t, conf.RefreshWorkers, 1)
	assertion.Equal(t, conf.RepackInterval.Duration, 24*time.Hour)
}

func TestReadGitDataService(t *testing.T) {
	conf, err := ReadGitDataService(writeFile(t, `
dsn: "build:build@tcp(localhost:3306)/build"
github: {
	app_id:           1
	installation_id:  2
	private_key_file: "/etc/github/privatekey.pem"
}
git_data: storage: {
	endpoint: "http://127.0.0.1:9000"
	bucket:   "git-data"
}
`))
	assertion.MustNoError(t, err)
	assertion.Equal(t, conf.Listen, ":8056")
	assertion.Equal(t, conf.GitData.Storage.Endpoint, "http://127.0.0.1:9000")
	assertion.Equal(t, conf.GitData.Storage.Bucket, "git-data")
}

func TestReadBFF(t *testing.T) {
	t.Run("Default", func(t *testing.T) {
		conf, err := ReadBFF(writeFile(t, `
api: "127.0.0.1:8081"
log_storage: endpoint: "http://127.0.0.1:9000"
`))
		assertion.MustNoError(t, err)
		assertion.Equal(t, conf.API, "127.0.0.1:8081")
		assertion.Equal(t, conf.LogStorage.Bucket, "logs")
	})

	t.Run("Service", func(t *testing.T) {
		_, err := ReadBFF(writeFile(t, `
api: "127.0.0.1:8081"
log_storage: service: {
	name:      "minio"
	namespace: "storage"
}
`))
		assertion.MustError(t, err)
	})
}

func TestReadArtifactUpdater(t *testing.T) {
	conf, err := ReadArtifactUpdater(writeFile(t, `
author_name:  "bot"
author_email: "bot@example.com"
nats: url:    "nats://localhost:4222"
build_api:    "127.0.0.1:8081"
`))
	assertion.MustNoError(t, err)
	assertion.Equal(t, conf.NATS.StreamName, "build")
	assertion.Equal(t, conf.NATS.Subject, "artifact.published")
	assertion.Equal(t, conf.NATS.ConsumerName, "artifact-updater")
	assertion.True(t, conf.GitHub == nil)
}

func TestObjectStorage_SecretAccessKey(t *testing.T) {
	t.Run("File", func(t *testing.T) {
		s := &ObjectStorage{SecretAccessKeyFile: writeFile(t, "secret\n")}
		v, err := s.SecretAccessKey()
		assertion.MustNoError(t, err)
		assertion.Equal(t, v, "secret")
	})

	t.Run("Empty", func(t *testing.T) {
		s := &ObjectStorage{}
		v, err := s.SecretAccessKey()
		assertion.MustNoError(t, err)
		assertion.Equal(t, v, "")
	})
}

func writeFile(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "config.cue")
	assertion.MustNoError(t, os.WriteFile(p, []byte(content), 0644))
	return p
}

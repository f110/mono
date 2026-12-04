dsn:       "build:build@tcp(127.0.0.1:13306)/build"
addr:      "127.0.0.1:8081"
namespace: "default"
leader_election: {
	lease_lock_name:      "builder"
	lease_lock_namespace: "default"
}
kubeconfig:          ".kwok/kubeconfig"
emulate_job_control: true
github: {
	app_id:           51841
	installation_id:  6365451
	private_key_file: "github-privatekey.pem"
}
log_storage: {
	endpoint:               "http://127.0.0.1:9000"
	bucket:                 "logs"
	access_key:             "minioadmin"
	secret_access_key_file: "go/build/dev/config/minio-secret-access-key"
}
bazel_mirror: {
	storage: {
		endpoint:               "http://127.0.0.1:9000"
		bucket:                 "build"
		access_key:             "minioadmin"
		secret_access_key_file: "go/build/dev/config/minio-secret-access-key"
	}
	prefix: "releases.bazel.build/"
}
git_data_service_url: "127.0.0.1:8056"
git_data_updater_url: "127.0.0.1:8057"

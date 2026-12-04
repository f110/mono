dsn:    "build:build@tcp(127.0.0.1:13306)/build"
listen: "127.0.0.1:8057"
github: {
	app_id:           51841
	installation_id:  6365451
	private_key_file: "github-privatekey.pem"
}
git_data: storage: {
	endpoint:               "http://127.0.0.1:9000"
	bucket:                 "git-data"
	access_key:             "minioadmin"
	secret_access_key_file: "go/build/dev/config/minio-secret-access-key"
}
refresh_interval: "1h"

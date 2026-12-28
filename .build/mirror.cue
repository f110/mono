jobs: mirror_bazel: {
	command: "run"
	targets: ["//cmd/rotarypress"]
	args: [
		"--bucket=mirror",
		"--endpoint=http://incluster.storage.svc.cluster.local:9000",
		"--region=US",
		"--access-key=I4e91N6IGSeJfxsq",
		"--secret-access-key-file=/var/vault/globemaster/storage/token/secretkey",
		"--github-app-id=51841",
		"--github-installation-id=6365451",
		"--github-private-key-file=/var/vault/globemaster/github-app/privatekey",
	]
	platforms: ["@rules_go//go/toolchain:linux_amd64"]
	secrets: [
		{
			mount_path:  "/var/vault/globemaster/storage/token"
			vault_mount: "globemaster"
			vault_path:  "storage/mirror-bazel/token"
			vault_key:   "secretkey"
		},
		{
			mount_path:  "/var/vault/globemaster/github-app"
			vault_mount: "globemaster"
			vault_path:  "github-app/loadmaster"
			vault_key:   "privatekey"
		},
	]
	cpu_limit: "1000m"
	event: ["manual"]
}

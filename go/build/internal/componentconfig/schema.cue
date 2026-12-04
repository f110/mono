package componentconfig

// The string which time.ParseDuration accepts. e.g. "30s", "1h30m"
#Duration: =~"^([0-9]+(\\.[0-9]+)?(ns|us|µs|ms|s|m|h))+$"

#GitHub: {
	app_id!:           int
	installation_id!:  int
	private_key_file!: string
}

#ObjectStorage: {
	{
		endpoint!: string
		service?:  _|_
	} | {
		// The Service of Kubernetes of the object storage. The endpoint is found from kube-apiserver.
		service!: {
			name!:      string
			namespace!: string
			port:       *8080 | int
		}
		endpoint?: _|_
	}
	region:                 *"" | string
	bucket!:                string
	access_key:             *"" | string
	secret_access_key_file: *"" | string
	ca_file:                *"" | string
}

// The storage of the repositories of git-data-service. Either dsn or storage is required.
#GitDataBackend: {
	// Data source name of the database which stores the repositories. It is not the database of build.
	dsn?: string
	// Disable the in-memory cache of the objects which are read from the database.
	disable_object_cache: *false | bool
	storage?: #ObjectStorage & {endpoint!: string}
	memcached_endpoint:      *"" | string
	disable_inflate_pack:    *false | bool
	repository_init_timeout: *"5m" | #Duration
}

// The in-memory cache of the packfiles in the object storage.
#PackfileCache: {
	// Maximum total bytes of the cached packfiles. If zero, the cache is disabled.
	size:           *268435456 | int
	ttl:            *"1h" | #Duration
	sweep_interval: *"6h" | #Duration
}

#Builder: {
	// The identity of the leader election. If empty, the random value is used.
	id:   *"" | string
	dsn!: string
	addr: *"127.0.0.1:8081" | string
	// The namespace which the jobs are created in.
	namespace:     *"" | string
	dashboard_url: *"http://localhost" | string
	// Start without kube-apiserver.
	dev: *false | bool
	// Path of the kubeconfig. If empty, the in-cluster config is used.
	kubeconfig: *"" | string
	// Enable the dev-only CompleteTask RPC against a kwok-emulated kube-apiserver.
	emulate_job_control: *false | bool
	// Directory of the fixture logs served as pod logs by kwok. If empty, go/build/dev/jobresult under the bazel workspace.
	emulate_job_fixture_dir: *"" | string
	// If not specified, the leader election is disabled.
	leader_election?: {
		lease_lock_name!:      string
		lease_lock_namespace!: string
	}
	github!: #GitHub
	// The name of Secret which contains the id, the installation id and the private key of GitHub App.
	github_app_secret_name: *"" | string
	log_storage!: #ObjectStorage & {bucket: *"logs" | string}
	vault?: {
		addr!: string
		// If empty, the service account of Kubernetes is used to log in.
		token_file:                 *"" | string
		service_account_token_file: *"/var/run/secrets/kubernetes.io/serviceaccount/token" | string
		k8s_auth_path:              *"auth/kubernetes" | string
		k8s_auth_role:              *"" | string
	}
	bazel_image:           *"ghcr.io/f110/bazel-container" | string
	use_bazelisk:          *false | bool
	default_bazel_version: *"3.2.0" | string
	// The URL of the remote cache which is passed to bazel.
	remote_cache: *"" | string
	// Enable Remote Asset API. This is experimental.
	remote_asset: *false | bool
	pull_always:  *false | bool
	// The mirror of the binaries of bazel.
	bazel_mirror?: {
		url:      *"" | string
		storage!: #ObjectStorage
		prefix:   *"" | string
	}
	central_registry_mirror_url: *"" | string
	sidecar_image:               *"registry.f110.dev/build/sidecar" | string
	// The limits of the task. If the job sets the limits, the value of the job is used.
	task_cpu_limit:    *"1000m" | string
	task_memory_limit: *"4096Mi" | string
	// The nodes which the jobs are not assigned to.
	exclude_nodes: *[] | [...string]
	// Upload the collected artifacts to the OCI registry named in the repository of cd_artifact.
	artifact_upload:            *false | bool
	artifact_registry_insecure: *false | bool
	// gRPC address of the builder API which the collect sidecar uploads to. If empty, the artifacts are not collected.
	artifact_builder_addr: *"" | string
	// NATS to publish the events of the uploaded artifacts. If not specified, no event is published.
	nats?: {
		url!:        string
		stream_name: *"build" | string
		subject:     *"artifact.published" | string
	}
	// URL of the public key of heimdallr to verify the token of the requests to /mcp. If empty, MCP is not served.
	public_key_url: *"" | string
	// Enable GC of the jobs.
	with_gc: *false | bool
	// Interval between polls of the third-party repositories for external_release triggers.
	external_release_poll_interval: *"1h" | #Duration
	// Interval between scans of the github_event table for PENDING/FAILED rows.
	event_reconcile_interval: *"30s" | #Duration
	// Time after created_at at which an unfinished github_event row is moved to EXPIRED.
	event_max_processing_duration: *"30m" | #Duration
	// Interval between scans of the pending tasks to start them.
	task_schedule_interval: *"30s" | #Duration
	// git-data-service which the reconcilers read the repositories from. If empty, the reconcilers read from GitHub.
	git_data_service_url: *"" | string
	// git-data-updater which syncs the pushed repository before building it. If empty, the pushed repository is not synced.
	git_data_updater_url: *"" | string
	// Fetch the source tree from git-data-service instead of cloning from GitHub.
	clone_from_git_data_service: *false | bool
}

#GitDataService: {
	dsn!:           string
	listen:         *":8056" | string
	github!:        #GitHub
	git_data!:      #GitDataBackend
	packfile_cache: #PackfileCache
}

#GitDataUpdater: {
	dsn!:           string
	listen:         *":8057" | string
	github!:        #GitHub
	git_data!:      #GitDataBackend
	packfile_cache: #PackfileCache
	// The path of the lock file in the bucket of git_data.storage. If empty, the lock is not acquired.
	// If git_data.dsn is set, the named lock of the database is used instead.
	lock_file_path:    *"" | string
	refresh_interval!: #Duration
	refresh_timeout:   *"1m" | #Duration
	refresh_workers:   *1 | int
	// Interval for repacking the repositories which are stored in the database. If zero, the repack is disabled.
	repack_interval: *"24h" | #Duration
}

#BFF: {
	addr: *"" | string
	// The address of the API of builder.
	api!: string
	// If empty, the Git Data page is disabled.
	git_data_service_url: *"" | string
	log_storage!: #ObjectStorage & {endpoint!: string, bucket: *"logs" | string}
	// The directory of the assets of the frontend. If empty, the assets are not served.
	assets: *"" | string
}

#ArtifactUpdater: {
	author_name!:  string
	author_email!: string
	nats!: {
		url!:          string
		stream_name:   *"build" | string
		subject:       *"artifact.published" | string
		consumer_name: *"artifact-updater" | string
	}
	// The address of the API of builder.
	build_api!: string
	// If not specified, the repositories are accessed without authentication.
	github?:                    #GitHub
	artifact_registry_insecure: *false | bool
}

BAZEL ?= bazel
GO ?= $(BAZEL) run @rules_go//go --

update-deps:
	$(GO) mod tidy
	$(BAZEL) mod tidy
	$(BAZEL) run //:gazelle

.PHONY: tidy
tidy:
	$(GO) mod tidy

gen:
	bazel query 'kind(vendor_ddl, //go/...)' | xargs -n1 bazel run
	bazel query 'kind(vendor_grpc_source, //go/...)' | xargs -n1 bazel run
	bazel query 'kind(vendor_proto_source, //go/...)' | xargs -n1 bazel run
	bazel query 'kind(vendor_kubeproto, //go/...)' | xargs -n1 bazel run
	bazel query 'kind(_vendor_ts, //ts/...)' | xargs -n1 bazel run
	bazel query 'kind("_write_source_file", //...)' | xargs -n1 bazel run

deb_packages.bzl: deb_packages.yaml
	bazel run //build/private/deb_manager -- -conf $(CURDIR)/deb_packages.yaml -macro $(CURDIR)/build/rules/deb/deb_pkg.bzl $(CURDIR)/deb_packages.bzl

.PHONY: update-deps gen

INSTALL_DIR ?= $(HOME)/local/bin

.PHONY: install-codexel
install-codexel:
	$(BAZEL) build //go/cmd/codexel
	install -d $(INSTALL_DIR)
	install -m 0755 $$($(BAZEL) cquery --output=files //go/cmd/codexel 2>/dev/null) $(INSTALL_DIR)/codexel

push-unifibackup:
	bazel run --platforms=@rules_go//go/toolchain:linux_arm64 //containers/unifibackup:push

DATABASE_HOST     = 127.0.0.1
DATABASE_PORT     = 13306
DATABASE_USER     = build
DATABASE_NAME     = build
DATABASE_PASSWORD = build

APP_ID          = 51841
INSTALLATION_ID = 6365451
PRIVATEKEY_FILE = $(CURDIR)/github-privatekey.pem

DSN = $(DATABASE_USER):$(DATABASE_PASSWORD)@tcp($(DATABASE_HOST):$(DATABASE_PORT))/$(DATABASE_NAME)
GITHUB = --github-app-id $(APP_ID) --github-installation-id $(INSTALLATION_ID) --github-private-key-file $(PRIVATEKEY_FILE)
BUILD_DEV_CONFIG = go/build/dev/config

.PHONY: run-bff
run-bff:
	bazel run --run_in_cwd //go/cmd/build -- bff --config $(BUILD_DEV_CONFIG)/bff.cue --log-level debug

.PHONY: run-api
# Runs the builder against the kwok-emulated kube-apiserver started by
# `bazel run //:env_build`. KUBECONFIG points at the kwok cluster and
# emulate_job_control enables the dev-only "complete task" action.
run-api:
	bazel run --run_in_cwd //go/cmd/build -- builder --config $(BUILD_DEV_CONFIG)/builder.cue --log-level debug

.PHONY: run-git-data-updater
# Runs the updater of the repositories which are served by `make run-git-data-service`.
run-git-data-updater:
	bazel run --run_in_cwd //go/cmd/build -- git-data-updater --config $(BUILD_DEV_CONFIG)/git-data-updater.cue --log-level debug

.PHONY: run-git-data-service
# Runs git-data-service for the repositories which are registered to the database of `make run-api`.
run-git-data-service:
	bazel run --run_in_cwd //go/cmd/build -- git-data-service --config $(BUILD_DEV_CONFIG)/git-data-service.cue --log-level debug

.PHONY: run-migrate
run-migrate:
	bazel run @protoc_ddl//cmd/migrate -- --schema $(CURDIR)/go/build/internal/database/schema.sql --driver mysql --dsn "$(DSN)" --execute

ISSUE_DSN = issue:issue@tcp($(DATABASE_HOST):$(DATABASE_PORT))/issue

.PHONY: run-issue
run-issue:
	bazel run //go/cmd/issue-server -- --addr 127.0.0.1:8094 --dsn "$(ISSUE_DSN)" --build-api 127.0.0.1:8081 --git-data-service 127.0.0.1:8056 $(GITHUB) --log-level debug

.PHONY: run-issue-migrate
run-issue-migrate:
	bazel run @protoc_ddl//cmd/migrate -- --schema $(CURDIR)/go/issue/database/schema.sql --driver mysql --dsn "$(ISSUE_DSN)" --execute

.PHONY: run-issue-ui
# Runs the dev server of the web UI. The requests of the API are proxied to
# the server started by `make run-issue`.
run-issue-ui:
	bazel run //ts/apps/issue:dev

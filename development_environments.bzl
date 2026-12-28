load("@rules_shell//shell:sh_binary.bzl", "sh_binary")

def register_development_environments():
    sh_binary(
        name = "env_build",
        srcs = ["//go/cmd/monodev"],
        args = [
            "env",
            "build",
            "--etcd=$(location @etcd//:bin)",
            "--minio=$(location @minio//:file)",
            "--kube-apiserver=$(location @kube-apiserver//:bin)",
            "--kwok=$(location @kwok//:file)",
        ],
        data = [
            "@etcd//:bin",
            "@minio//:file",
            "@kube-apiserver//:bin",
            "@kwok//:file",
        ],
    )

    sh_binary(
        name = "env_issue",
        srcs = ["//go/cmd/monodev"],
        args = [
            "env",
            "issue",
        ],
    )

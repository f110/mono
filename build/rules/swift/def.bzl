load("@rules_apple//apple:macos.bzl", "macos_unit_test")
load("@rules_apple//apple:providers.bzl", "apple_provider")
load("@rules_swift//swift:swift.bzl", "swift_library")

MINIMUM_OS_VERSION = "27.0"

def _xctest_runner_impl(ctx):
    return [
        apple_provider.make_apple_test_runner_info(
            test_runner_template = ctx.file._template,
            execution_requirements = {"requires-darwin": ""},
        ),
        DefaultInfo(),
    ]

xctest_runner = rule(
    implementation = _xctest_runner_impl,
    attrs = {
        "_template": attr.label(
            default = "//build/rules/swift:xctest_runner.template.sh",
            allow_single_file = True,
        ),
    },
    doc = "Runs the test bundle by xctest without xcodebuild, which blocks unless the developer mode of the machine is enabled.",
)

def swift_test(name, srcs, deps = [], data = [], copts = [], **kwargs):
    """Defines the unit test which is written with XCTest and runs on macOS.

    When shard_count is set, the tests are found from the symbols of the bundle. The tests which are inherited from the other class are not run then,
    and the target fails if it has the tests in the private or nested classes or the names other than ASCII.

    Args:
        name: Name of the target
        srcs: Source files of the tests
        deps: Dependencies of the tests
        data: Files which are available at runtime
        copts: Options of the compiler
        **kwargs: Arguments of macos_unit_test
    """
    swift_library(
        name = name + "_lib",
        testonly = True,
        srcs = srcs,
        copts = copts,
        features = ["swift.enable_v6"],
        tags = ["manual"],
        deps = deps,
    )

    macos_unit_test(
        name = name,
        data = data,
        minimum_os_version = MINIMUM_OS_VERSION,
        runner = "//build/rules/swift:xctest_runner",
        deps = [":" + name + "_lib"],
        **kwargs
    )

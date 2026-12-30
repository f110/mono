#!/bin/bash
set -euo pipefail

if [[ -n "${TEST_PREMATURE_EXIT_FILE:-}" ]]; then
  touch "$TEST_PREMATURE_EXIT_FILE"
fi

work_dir="$(mktemp -d "${TEST_TMPDIR:-/tmp}/xctest.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

bundle_path="%(test_bundle_path)s"
if [[ "$bundle_path" == *.xctest ]]; then
  cp -RL "$bundle_path" "$work_dir"
  chmod -R u+w "$work_dir"
else
  unzip -qq -d "$work_dir" "$bundle_path"
fi

if [[ -n "${TEST_SHARD_STATUS_FILE:-}" ]]; then
  touch "$TEST_SHARD_STATUS_FILE"
fi
args=()
if [[ -n "${TESTBRIDGE_TEST_ONLY:-}" ]]; then
  # The first shard runs all tests which match the filter because the other shards may have no test.
  if [[ "${TEST_SHARD_INDEX:-0}" -ne 0 ]]; then
    rm -f "${TEST_PREMATURE_EXIT_FILE:-}"
    exit 0
  fi
  args+=(-XCTest "$TESTBRIDGE_TEST_ONLY")
elif [[ "${TEST_TOTAL_SHARDS:-1}" -gt 1 ]]; then
  # xctest can't list the tests. The tests which are inherited from the other class are not found.
  # The async test also has the symbol of the closure in it.
  symbols="$(xcrun nm -jU "$work_dir"/*.xctest/Contents/MacOS/* | xcrun swift-demangle | LC_ALL=C sed -nE '/^@objc closure /d; /^@objc .*\.test[^.( ]*\(\)/p' | sort -u)"
  pattern='^@objc ([A-Za-z0-9_]+\.[A-Za-z0-9_]+)\.(test[A-Za-z0-9_]*)\(\).*'
  unsupported="$(LC_ALL=C sed -E "/$pattern/d" <<< "$symbols")"
  if [[ -n "$unsupported" ]]; then
    echo "error: the tests in the private or nested classes and the names other than ASCII can't be sharded:" >&2
    echo "$unsupported" >&2
    exit 1
  fi
  tests="$(LC_ALL=C sed -nE "s/$pattern/\1\/\2/p" <<< "$symbols" | sort -u)"
  shard="$(awk -v count="$TEST_TOTAL_SHARDS" -v shard="$TEST_SHARD_INDEX" 'NF && NR % count == shard' <<< "$tests" | paste -sd, -)"
  if [[ -z "$shard" ]]; then
    echo "error: no tests were found for the shard" >&2
    exit 1
  fi
  args+=(-XCTest "$shard")
fi

log="$work_dir/test.log"
exit_code=0
xcrun xctest ${args[@]+"${args[@]}"} "$work_dir"/*.xctest 2>&1 | tee -i "$log" || exit_code=$?

# The outermost suite is reported only when all tests have finished.
summary="$(sed -nE "/Test Suite '(All|Selected) tests' (passed|failed)/,\$p" "$log")"
if [[ -z "$summary" ]]; then
  echo "error: the process exited before all tests finished" >&2
  [[ "$exit_code" -ne 0 ]] || exit_code=1
else
  if [[ "$exit_code" -eq 0 ]] && ! grep -qE "Executed [1-9][0-9]* tests?," <<< "$summary"; then
    echo "error: no tests were executed" >&2
    exit_code=1
  fi
  if [[ -n "${TEST_PREMATURE_EXIT_FILE:-}" ]]; then
    rm -f "$TEST_PREMATURE_EXIT_FILE"
  fi
fi
exit "$exit_code"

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

args=()
if [[ -n "${TESTBRIDGE_TEST_ONLY:-}" ]]; then
  args+=(-XCTest "$TESTBRIDGE_TEST_ONLY")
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

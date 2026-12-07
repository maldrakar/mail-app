#!/usr/bin/env bash
# The single validation entry point: local runs, the agent test gate and CI all run this script.
# New validations are added here as further steps.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> [1/4] Format lint: swift format lint --strict"
swift format lint --strict --recursive Package.swift Sources Tests App

# The Xcode project of the app resolves the package's dependencies from a copy of
# Package.resolved; it must pin the versions `swift test` tests.
echo "==> [2/4] The app's Package.resolved matches the package's"
app_resolved=App/MailApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
if ! cmp -s Package.resolved "$app_resolved"; then
  echo "error: $app_resolved differs from Package.resolved." >&2
  echo "After changing the package's dependencies, copy Package.resolved there:" >&2
  echo "  cp Package.resolved $app_resolved" >&2
  exit 1
fi

echo "==> [3/4] Build: swift build"
swift build

# The test step has an outer time limit: a test that hangs where its own time limit cannot
# end it (a blocked thread) must fail the check, not stall it. MAIL_CHECK_TEST_LIMIT sets it in
# seconds; the default is far above a normal run. On expiry, on macOS, every process of the run
# is sampled into the log first (best effort), then the run is stopped, by process ID only.
test_limit=${MAIL_CHECK_TEST_LIMIT:-1200}
echo "==> [4/4] Test: swift test (time limit ${test_limit}s)"

# The process IDs below $1, children first then theirs.
descendants() {
  local child
  for child in $(ps -A -o pid= -o ppid= | awk -v parent="$1" '$2 == parent { print $1 }'); do
    echo "$child"
    descendants "$child"
  done
}

hang_dir=.build/check-test-hang
rm -rf "$hang_dir"
mkdir -p "$hang_dir"
swift test &
test_pid=$!
(
  deadline=$((SECONDS + test_limit))
  while kill -0 "$test_pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      touch "$hang_dir/expired"
      run=$(descendants "$test_pid")
      for pid in $run; do
        ps -o pid= -o ppid= -o command= -p "$pid" >>"$hang_dir/processes" 2>/dev/null || true
      done
      if [ "$(uname)" = Darwin ] && command -v sample >/dev/null; then
        # The deepest first: the test helper, which is what hangs.
        for pid in $(printf '%s\n' $run | awk '{ p[NR] = $0 } END { for (i = NR; i > 0; i--) print p[i] }'); do
          sample "$pid" 3 -file "$hang_dir/sample-$pid.txt" >"$hang_dir/sample-$pid.log" 2>&1 \
            || true
        done
      fi
      # shellcheck disable=SC2086
      kill -TERM $run "$test_pid" 2>/dev/null || true
      sleep 5
      # shellcheck disable=SC2086
      kill -KILL $run "$test_pid" 2>/dev/null || true
      exit 0
    fi
    sleep 1
  done
) &
watchdog_pid=$!
stop_watchdog() {
  local pids
  pids=$(descendants "$watchdog_pid")
  # shellcheck disable=SC2086
  kill "$watchdog_pid" $pids 2>/dev/null || true
  wait "$watchdog_pid" 2>/dev/null || true
}
trap stop_watchdog EXIT

if wait "$test_pid"; then test_status=0; else test_status=$?; fi
if [ -e "$hang_dir/expired" ]; then
  # The watchdog has stopped the run; let it finish.
  wait "$watchdog_pid" 2>/dev/null || true
  echo "==> The run's processes (pid, parent, command)" >&2
  cat "$hang_dir/processes" >&2 2>/dev/null || true
  for file in "$hang_dir"/sample-*.txt; do
    [ -e "$file" ] || continue
    pid=${file#"$hang_dir"/sample-}
    echo "==> Sample of process ${pid%.txt}" >&2
    cat "$file" >&2
  done
  echo "error: swift test did not finish within ${test_limit}s and was stopped." >&2
  echo "A test hangs; the samples above (macOS) show where each process of the run was." >&2
  exit 1
fi
stop_watchdog
trap - EXIT
if [ "$test_status" -ne 0 ]; then exit "$test_status"; fi

echo "==> All checks passed"

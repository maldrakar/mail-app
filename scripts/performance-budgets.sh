#!/usr/bin/env bash
# Measures one part of the ratio budgets of decision record 0028 and compares them, as the
# scheduled workflow .github/workflows/performance-budgets.yml does; also runs locally.
#
# Usage: scripts/performance-budgets.sh store|sync OUTDIR
#
#   store  The local store's and message list's measurement (StoreMeasurementTests, release
#          build) at 100,000 messages: rows 1 to 3 of the record. Runs on macOS and Linux.
#   sync   scripts/measure-first-sync.sh with five mailboxes and bodies, at 5,000 and then at
#          50,000 messages: row 4. Needs Dovecot 2.4 from Homebrew, so macOS in practice.
#
# Heavy: never part of scripts/check.sh. The sizes are the record's; the budget table
# (docs/performance-budgets.txt) names them (store.c100000, sync.c50000.m5), so a run at another
# size has none of its names and fails as missing.
#
# It builds what the part measures (outside the time limit), measures the part, compares its
# budgets (`performance-budgets --only <part>.`) and, if one did not pass, measures the whole part
# once more and compares again only the budgets that did not pass the first time, with the second
# measurement's numbers: a budget counts as broken only if it is outside its bound both times
# (record 0028). How a measurement is judged:
#   - A measurement that exits non-zero is not trusted, even if it wrote every number (the store
#     measurement writes its numbers at the end, also after a failed expectation): every budget of
#     that pass counts as not passed, whatever its ratio.
#   - Each measurement has a time limit (MAIL_BUDGETS_MEASURE_LIMIT seconds; default 1200 for
#     store, 1800 for sync, far above a normal run and below the workflow's job limits). At the
#     limit its whole process group is stopped (TERM, then KILL after 60 s, so that
#     measure-first-sync.sh stops its server) and the pass counts as not passed.
#   - A number the measurement did not write, or a ratio that cannot be computed, does not pass.
# The verdict after both passes: `passed` if pass 1 or pass 2 passed; `broken` if a ratio was
# outside its bound in both passes and both measurements succeeded; `timeout` if a measurement
# was stopped at its limit; otherwise `unmeasured` (a measurement failed or numbers were missing);
# `error` if the comparison itself could not run (an unreadable table or JSON line).
#
# Into OUTDIR (created if needed; it must not hold files of an earlier run) it writes:
#   PART-1.jsonl, PART-2.jsonl    the JSON lines of each measurement (the second only if needed)
#   PART-1.log, PART-2.log        the measurements' output
#   compare-1.txt, compare-2.txt  the printed comparisons
#   failed-1.txt, failed-2.txt    the ids of the budgets that did not pass
#   verdict                       passed, broken, unmeasured, timeout or error
#   report.md                     what each pass found, for an issue
# Exit status: 0 passed; 1 broken, unmeasured or timeout; 2 wrong use or error.
set -euo pipefail

usage() {
  echo "usage: $0 store|sync OUTDIR" >&2
  exit 2
}
[ $# -eq 2 ] || usage
PART=$1
case "$PART" in
store) LIMIT=${MAIL_BUDGETS_MEASURE_LIMIT:-1200} ;;
sync) LIMIT=${MAIL_BUDGETS_MEASURE_LIMIT:-1800} ;;
*) usage ;;
esac
case "$LIMIT" in
'' | *[!0-9]*) usage ;;
esac
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
if [ -n "$(ls -A "$OUT")" ]; then
  echo "$0: $OUT is not empty" >&2
  exit 2
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> Building the comparison command"
swift build --product performance-budgets >"$OUT/build.log" 2>&1 || {
  cat "$OUT/build.log" >&2
  echo error >"$OUT/verdict"
  exit 2
}
COMPARE="$(swift build --show-bin-path)/performance-budgets"
# Compared instead of a failed measurement's numbers: every budget then reads as not measured.
: >"$OUT/none.jsonl"

# Builds what `measure` runs, so that a cold build does not count against the time limit. A
# failure here is left to the measurement, which then fails too.
prebuild() {
  case "$PART" in
  # The measurement's own command without MAIL_STORE_MEASURE: it builds, and skips the suite.
  # (`swift build --build-tests` with the same flags is not the same build: each rebuilds the
  # other's in release.)
  store)
    env -u MAIL_STORE_MEASURE \
      swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement
    ;;
  # The same build as measure-first-sync.sh's.
  sync)
    swift build -c release --product mail-app --build-path .build/measure \
      -Xswiftc -DMAIL_APP_TEST_CREDENTIALS
    ;;
  esac
}

# Measures the part once, appending its JSON lines to $1.
measure() {
  local json=$1
  case "$PART" in
  store)
    MAIL_STORE_MEASURE=1 MAIL_STORE_MEASURE_COUNT=100000 MAIL_MEASURE_OUTPUT="$json" \
      swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement
    ;;
  sync)
    scripts/measure-first-sync.sh 5000 --mailboxes 5 --bodies --json "$json" &&
      scripts/measure-first-sync.sh 50000 --mailboxes 5 --bodies --json "$json"
    ;;
  esac
}

# Runs `measure "$1"` with its output in $2, in a process group of its own, for at most LIMIT
# seconds; returns its exit status, or 124 when the limit stopped it (and then creates $3). Not
# GNU timeout, which macOS lacks.
measure_with_limit() {
  local json=$1 log=$2 marker=$3 pid watchdog status=0
  # Job control gives the background job its own process group, so that the limit stops every
  # process of it (swift test's helpers, the sync client, the message generator).
  set -m
  measure "$json" >"$log" 2>&1 &
  pid=$!
  set +m
  (
    deadline=$((SECONDS + LIMIT))
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$SECONDS" -ge "$deadline" ]; then
        touch "$marker"
        kill -TERM -- "-$pid" 2>/dev/null || true
        for _ in $(seq 60); do
          kill -0 -- "-$pid" 2>/dev/null || exit 0
          sleep 1
        done
        kill -KILL -- "-$pid" 2>/dev/null || true
        exit 0
      fi
      sleep 1
    done
  ) &
  watchdog=$!
  wait "$pid" || status=$?
  if [ -e "$marker" ]; then
    wait "$watchdog" 2>/dev/null || true
    return 124
  fi
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  return "$status"
}

# Measures and compares pass $1 (1 or 2), with any further comparison options. Sets STATUS to
# the comparison's exit status (1 whenever the measurement failed) and OUTCOME to passed,
# outside (a ratio outside its bound, the measurement succeeded), not-measured, timed-out or
# error.
run_pass() {
  local pass=$1
  shift
  local json="$OUT/$PART-$pass.jsonl" log="$OUT/$PART-$pass.log" marker="$OUT/timed-out-$pass"
  local measured=0 found
  # An empty file, so that a measurement that wrote nothing shows its numbers as missing.
  : >"$json"
  echo "==> Measuring the $PART part (pass $pass, limit ${LIMIT}s; output in $log)"
  measure_with_limit "$json" "$log" "$marker" || measured=$?
  if [ -e "$marker" ]; then
    echo "The measurement was stopped at its time limit of ${LIMIT}s; the end of its output:"
    tail -n 40 "$log"
  elif [ "$measured" -ne 0 ]; then
    echo "The measurement failed (exit $measured); the end of its output:"
    tail -n 40 "$log"
  fi
  echo "==> Comparing (pass $pass)"
  STATUS=0
  "$COMPARE" --only "$PART." --failed "$OUT/failed-$pass.txt" "$@" "$json" \
    >"$OUT/compare-$pass.txt" 2>&1 || STATUS=$?
  cat "$OUT/compare-$pass.txt"
  if [ "$STATUS" -ge 2 ]; then
    OUTCOME=error
    found="the comparison could not run"
  elif [ -e "$marker" ]; then
    OUTCOME=timed-out
    found="the measurement was stopped at its time limit of ${LIMIT}s"
  elif [ "$measured" -ne 0 ]; then
    OUTCOME=not-measured
    found="the measurement failed with exit status $measured"
  elif [ "$STATUS" -eq 0 ]; then
    OUTCOME=passed
    found="every ratio checked is within its bound"
  elif grep -Eq ' (MISSING|INVALID) ' "$OUT/compare-$pass.txt"; then
    OUTCOME=not-measured
    found="numbers are missing or cannot be divided"
  else
    OUTCOME=outside
    found="a ratio is outside its bound"
  fi
  if [ "$OUTCOME" != error ] && [ "$measured" -ne 0 ]; then
    # A failed measurement's numbers are not trusted: every budget of the pass counts as not
    # passed (the table above still shows them, for the record).
    STATUS=0
    "$COMPARE" --only "$PART." --failed "$OUT/failed-$pass.txt" "$@" "$OUT/none.jsonl" \
      >/dev/null 2>&1 || STATUS=$?
    if [ "$STATUS" -ne 1 ]; then
      OUTCOME=error
      found="$found, and the comparison could not run"
      STATUS=2
    else
      found="$found, so its numbers are not trusted: every budget counts as not passed,"
      found="$found whatever its table shows"
    fi
  fi
  echo "==> Pass $pass: $found"
  {
    echo
    if [ "$pass" -eq 1 ]; then
      echo "First measurement: $found (see $PART-$pass.log)."
    else
      echo "Measured once more, judging only the budgets that did not pass the first time:" \
        "$found (see $PART-$pass.log)."
    fi
    echo
    echo '```'
    cat "$OUT/compare-$pass.txt"
    echo '```'
  } >>"$OUT/report.md"
}

finish() {
  echo "$1" >"$OUT/verdict"
  echo "==> The $PART part: $1"
  case "$1" in
  passed) exit 0 ;;
  error) exit 2 ;;
  *) exit 1 ;;
  esac
}

echo "## Part: $PART" >"$OUT/report.md"
echo "==> Building what the $PART part measures (output in $OUT/prebuild.log)"
prebuild >"$OUT/prebuild.log" 2>&1 || echo "The build failed; the measurement will show it."

run_pass 1
FIRST=$OUTCOME
case "$FIRST" in
passed) finish passed ;;
error) finish error ;;
esac
run_pass 2 --recheck "$OUT/failed-1.txt"
case "$OUTCOME" in
passed) finish passed ;;
error) finish error ;;
esac
if [ "$FIRST" = outside ] && [ "$OUTCOME" = outside ]; then
  finish broken
elif [ "$FIRST" = timed-out ] || [ "$OUTCOME" = timed-out ]; then
  finish timeout
else
  finish unmeasured
fi

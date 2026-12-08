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
# It measures the part, compares its budgets (`performance-budgets --only <part>.`) and, if one
# did not pass, measures the whole part once more and compares again only the budgets that did
# not pass the first time, with the second measurement's numbers: a budget counts as broken only
# if it is outside its bound both times (record 0028). A number the measurement did not write (it
# failed) counts as not passing. Into OUTDIR (created if needed; it must not hold files of an
# earlier run) it writes:
#   PART-1.jsonl, PART-2.jsonl    the JSON lines of each measurement (the second only if needed)
#   PART-1.log, PART-2.log        the measurements' output
#   compare-1.txt, compare-2.txt  the printed comparisons
#   failed-1.txt, failed-2.txt    the ids of the budgets that did not pass
#   verdict                       passed, broken, or error (the comparison could not run)
#   report.md                     the comparisons, for an issue
# Exit status: 0 passed, 1 broken, 2 wrong use or the comparison could not run.
set -euo pipefail

usage() {
  echo "usage: $0 store|sync OUTDIR" >&2
  exit 2
}
[ $# -eq 2 ] || usage
PART=$1
case "$PART" in
store | sync) ;;
*) usage ;;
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

# Measures the part once, appending its JSON lines to $1; its output goes to $2.
measure() {
  local json=$1 log=$2
  case "$PART" in
  store)
    MAIL_STORE_MEASURE=1 MAIL_STORE_MEASURE_COUNT=100000 MAIL_MEASURE_OUTPUT="$json" \
      swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement >"$log" 2>&1
    ;;
  sync)
    scripts/measure-first-sync.sh 5000 --mailboxes 5 --bodies --json "$json" >"$log" 2>&1 &&
      scripts/measure-first-sync.sh 50000 --mailboxes 5 --bodies --json "$json" >>"$log" 2>&1
    ;;
  esac
}

# Measures and compares pass $1 (1 or 2), with any further comparison options; sets STATUS to the
# comparison's exit status.
run_pass() {
  local pass=$1
  shift
  local json="$OUT/$PART-$pass.jsonl" log="$OUT/$PART-$pass.log"
  # An empty file, so that a measurement that wrote nothing shows its numbers as missing.
  : >"$json"
  echo "==> Measuring the $PART part (pass $pass; output in $log)"
  MEASURED=0
  measure "$json" "$log" || MEASURED=$?
  if [ "$MEASURED" -ne 0 ]; then
    echo "The measurement failed (exit $MEASURED); the end of its output:"
    tail -n 40 "$log"
  fi
  echo "==> Comparing (pass $pass)"
  STATUS=0
  "$COMPARE" --only "$PART." --failed "$OUT/failed-$pass.txt" "$@" "$json" \
    >"$OUT/compare-$pass.txt" 2>&1 || STATUS=$?
  cat "$OUT/compare-$pass.txt"
  {
    echo
    if [ "$pass" -eq 1 ]; then
      echo "First measurement:"
    else
      echo "Measured once more; only the budgets that did not pass the first time are judged:"
    fi
    if [ "$MEASURED" -ne 0 ]; then
      echo "(the measurement failed with exit status $MEASURED; see $PART-$pass.log)"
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
  broken) exit 1 ;;
  *) exit 2 ;;
  esac
}

echo "## Part: $PART" >"$OUT/report.md"
run_pass 1
case "$STATUS" in
0) finish passed ;;
1) ;;
*) finish error ;;
esac
run_pass 2 --recheck "$OUT/failed-1.txt"
case "$STATUS" in
0) finish passed ;;
1) finish broken ;;
*) finish error ;;
esac

#!/usr/bin/env bash
# Runs one candidate's evaluation program against a fresh test server with seeded fixtures.
#
#   Spikes/imap-eval/run.sh CANDIDATE [CHECK...]
#
# CANDIDATE is a directory next to this script holding `build.sh`, which builds the program
# (output to stderr) and prints the executable's path as its last stdout line. Each CHECK runs as a
# separate process under `/usr/bin/time -l`, so peak memory is per check. Default checks:
#   connect mailboxes fetch10k sync idle bigbody store-move kill timeout cancel
# Programs read MAIL_TEST_* (see scripts/mail-test-server.sh), EVAL_CTL (server-ctl.sh with the
# server directory bound) and EVAL_BLACKHOLE_PORT (accepts TCP connections and never answers), and
# print `CHECK <item> | works|effort|unsupported|fail | <evidence>` and `METRIC <name>=<value>` lines.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
candidate=${1:?usage: run.sh CANDIDATE [CHECK...]}
shift
checks=${*:-connect mailboxes fetch10k sync idle bigbody store-move kill timeout cancel}

echo "== building $candidate" >&2
exe=$("$here/$candidate/build.sh" | tail -n 1)
[ -x "$exe" ] || {
  echo "build did not produce an executable: $exe" >&2
  exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/imap-eval.XXXXXX")
blackhole_pid=""
MAIL_TEST_SERVER_DIR=""
cleanup() {
  [ -z "$blackhole_pid" ] || kill "$blackhole_pid" 2>/dev/null || true
  [ -z "$MAIL_TEST_SERVER_DIR" ] || "$repo/scripts/mail-test-server.sh" stop "$MAIL_TEST_SERVER_DIR" || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

"$repo/scripts/mail-test-server.sh" start >"$work/server.env"
set -a
# shellcheck disable=SC1091
source "$work/server.env"
set +a
python3 -I "$here/fixtures.py" "$MAIL_TEST_MAILDIR1" "$MAIL_TEST_MAILDIR2"
# Index the mailboxes and fill Dovecot's cache once, so every candidate measures a warm server.
dove() { "$repo/scripts/mail-test-server.sh" doveadm "$MAIL_TEST_SERVER_DIR" "$@"; }
dove fetch -u alice 'uid flags size.physical date.received imap.envelope imap.bodystructure' \
  mailbox INBOX all >/dev/null
dove mailbox status -u alice 'messages uidnext highestmodseq' INBOX Sync Big
export EVAL_CTL="$here/server-ctl.sh $MAIL_TEST_SERVER_DIR"

python3 -I -c '
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(16)
print(s.getsockname()[1], flush=True)
held = []
while True:
    c, _ = s.accept(); held.append(c)
' >"$work/blackhole.port" &
blackhole_pid=$!
while [ ! -s "$work/blackhole.port" ]; do sleep 0.05; done
EVAL_BLACKHOLE_PORT=$(cat "$work/blackhole.port")
export EVAL_BLACKHOLE_PORT

for check in $checks; do
  echo "### $check"
  started=$(python3 -I -c 'import time; print(time.time())')
  /usr/bin/time -l "$exe" "$check" 2>"$work/time.err" &
  pid=$!
  # The watchdog's sleep must not hold our stdout open, or a pipe reading run.sh waits for it.
  (sleep 180 >/dev/null 2>&1 && kill -9 "$pid" 2>/dev/null && echo "WATCHDOG: $check killed after 180 s") &
  watchdog=$!
  status=0
  wait "$pid" || status=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  # Program stderr minus the time(1) report.
  sed -n '/real.*user.*sys/q;p' "$work/time.err" >&2
  python3 -I -c 'import time,sys; print("METRIC %s.process_wall_s=%.2f" % (sys.argv[2], time.time()-float(sys.argv[1])))' \
    "$started" "$check"
  awk -v c="$check" '/maximum resident set size/ {printf "METRIC %s.peak_rss_mb=%.1f\n", c, $1/1048576}
    /peak memory footprint/ {printf "METRIC %s.peak_footprint_mb=%.1f\n", c, $1/1048576}' "$work/time.err"
  echo "EXIT $check=$status"
  # A check may have stopped or killed the session processes; resume any stopped ones.
  "$here/server-ctl.sh" "$MAIL_TEST_SERVER_DIR" imap-signal CONT 2>/dev/null || true
done

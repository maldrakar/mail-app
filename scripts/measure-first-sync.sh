#!/usr/bin/env bash
# Speed measurement of a first sync through the command-line client (stage 1, piece 6).
#
# Usage: scripts/measure-first-sync.sh [COUNT] [--mailboxes N] [--bodies] [--tls] [--json PATH]
#        (default COUNT: 50000)
#
# Heavy: not part of scripts/check.sh or scripts/integration.sh; run it on request. It
#   1. starts a throwaway Dovecot (scripts/mail-test-server.sh; needs `brew install dovecot`),
#   2. writes COUNT generated messages into the first test user's INBOX (realistic header sizes:
#      one to three recipients, every 50th message with 150-300 recipients, every 5th subject
#      non-ASCII, some threads with References, some multipart; dates spread over three years),
#   3. builds the client in release mode with the test credential store compiled in
#      (-DMAIL_APP_TEST_CREDENTIALS, in .build/measure so normal builds are not disturbed); the
#      secret goes to a file in the run's temporary directory, never to the Keychain,
#   4. adds the account, runs a first sync and a second (no-change) sync, each timed with
#      /usr/bin/time, and runs `verify --deep`,
#   5. prints wall time, messages per second, peak memory and the database size, then stops the
#      server and removes everything it created.
#
# Options (without any, the steps and printed lines are those above, so runs stay comparable
# with the recorded baseline):
#   COUNT and N are decimal numbers; leading zeros are ignored (08 is 8).
#   --mailboxes N  Spread the COUNT messages over N mailboxes (1-50, default 1) of uneven size:
#                  INBOX gets half of them, the other N-1 (Sent, then Archive, Lists, ...) share
#                  the rest in the ratio N-1 : N-2 : ... : 1. Same message shapes, dates spread
#                  over three years in every mailbox.
#   --bodies       After the header syncs and `verify --deep`, set the account's body retention
#                  to `all` (the generated dates span three years; the default keeps 90 days, and
#                  no generated message comes near the 25 MB limit that leaves a body for on
#                  demand), then time a one-pass `sync --bodies` and report bodies/s, MB/s, peak
#                  memory and the size of the bodies directory. Fails unless the sync exits 0 and
#                  `status` and `mailboxes` show every message's body stored (none queued, left
#                  for on demand or failed).
#   --json PATH    Also append one JSON object per measured number to PATH (default: the
#                  environment variable MAIL_MEASURE_OUTPUT; none when both are unset), for
#                  example {"name":"sync.c50000.m1.first.wall","value":5.9,"unit":"s"}; units are
#                  s, MB, MB_per_s, per_s and count. Written only when the whole run succeeded.
#                  Names are sync.c<COUNT>.m<N>.<step> (runs of another COUNT or N are not
#                  comparable), the step one of server.messages, server.mailboxes,
#                  server.maildir, first.wall, first.rate, first.peak_memory, second.wall,
#                  second.peak_memory, database.size, stored.messages and, with --bodies,
#                  bodies.wall, bodies.rate (bodies per second), bodies.mb_rate (MB_per_s),
#                  bodies.peak_memory, bodies.downloaded, bodies.downloaded_size (raw messages, as
#                  `status` reports them) and bodies.directory (disk use of the bodies directory).
#                  --bodies changes no header-sync number, so it adds no name part; --tls
#                  changes them all, so its runs are named sync.c<COUNT>.m<N>.tls.<step>.
#   --tls          Connect over implicit TLS (the server's IMAPS port, `--security tls`) instead
#                  of plaintext, and print the connection in the result. The client verifies the
#                  server's per-run certificate (MAIL_TEST_TLS_CERT) as its only trust root,
#                  through MAIL_APP_TEST_TRUST_ROOTS_FILE, a setting that exists only in the test
#                  build of step 3 (Sources/MailCLI/TestTrustRoots.swift); verification is never
#                  turned off. TLS is terminated by scripts/mail-test-tls-proxy.py (Python's ssl
#                  module, one thread per connection) in front of Dovecot's plaintext port, not by
#                  Dovecot (see scripts/mail-test-server.sh), so the numbers include that proxy's
#                  cost, which a real server's TLS does not have.
set -euo pipefail
# /usr/bin/time and awk follow the locale: decimals with a comma would break the JSON lines.
export LC_ALL=C

usage() {
  echo "usage: $0 [COUNT] [--mailboxes N] [--bodies] [--tls] [--json PATH]" >&2
  exit 64
}
COUNT=""
MAILBOXES=1
BODIES=0
TLS=0
JSON_PATH="${MAIL_MEASURE_OUTPUT:-}"
while [ $# -gt 0 ]; do
  case "$1" in
  --mailboxes)
    [ $# -ge 2 ] || usage
    MAILBOXES=$2
    shift 2
    ;;
  --bodies) BODIES=1 && shift ;;
  --tls) TLS=1 && shift ;;
  --json)
    [ $# -ge 2 ] || usage
    JSON_PATH=$2
    shift 2
    ;;
  -*) usage ;;
  *)
    [ -z "$COUNT" ] || usage
    COUNT=$1
    shift
    ;;
  esac
done
COUNT="${COUNT:-50000}"
case "$COUNT" in
'' | *[!0-9]*) usage ;;
esac
case "$MAILBOXES" in
'' | *[!0-9]*) usage ;;
esac
COUNT=$((10#$COUNT))
MAILBOXES=$((10#$MAILBOXES))
if [ "$MAILBOXES" -lt 1 ] || [ "$MAILBOXES" -gt 50 ]; then
  echo "$0: --mailboxes must be 1 to 50" >&2
  exit 64
fi
if [ "$MAILBOXES" -gt 1 ] && [ "$COUNT" -lt $((MAILBOXES * MAILBOXES)) ]; then
  echo "$0: $MAILBOXES mailboxes need at least $((MAILBOXES * MAILBOXES)) messages" >&2
  exit 64
fi
if [ -n "$JSON_PATH" ]; then
  case "$JSON_PATH" in
  /*) ;;
  *) JSON_PATH="$PWD/$JSON_PATH" ;;
  esac
  [ -d "$(dirname "$JSON_PATH")" ] || {
    echo "$0: --json: $(dirname "$JSON_PATH") is not a directory" >&2
    exit 64
  }
fi
PROFILE="sync.c$COUNT.m$MAILBOXES"
[ "$TLS" -eq 0 ] || PROFILE="$PROFILE.tls"

cd "$(dirname "${BASH_SOURCE[0]}")/.."

WORK=$(mktemp -d "${TMPDIR:-/tmp}/measure.XXXXXX")
MAIL_TEST_SERVER_DIR=""
SYNC_PID=""
cleanup() {
  local status=$?
  # A second Ctrl-C or TERM during the cleanup must not cut it short and leave Dovecot running.
  trap '' INT TERM
  trap - EXIT
  # A timed sync still running (the script alone was signalled): stop the client (time(1)
  # itself waits for it), then wait for both.
  if [ -n "$SYNC_PID" ] && kill -0 "$SYNC_PID" 2>/dev/null; then
    pkill -TERM -P "$SYNC_PID" 2>/dev/null || true
    wait "$SYNC_PID" 2>/dev/null || true
  fi
  # Interrupted after the server started but before its details were read: read them here.
  if [ -z "$MAIL_TEST_SERVER_DIR" ] && [ -s "$WORK/server.env" ]; then
    MAIL_TEST_SERVER_DIR=$(
      # shellcheck disable=SC1091
      source "$WORK/server.env" && printf '%s' "$MAIL_TEST_SERVER_DIR"
    ) || true
  fi
  if [ -n "$MAIL_TEST_SERVER_DIR" ]; then
    scripts/mail-test-server.sh stop "$MAIL_TEST_SERVER_DIR" >/dev/null || status=1
  fi
  rm -rf "$WORK"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "==> Starting the test mail server"
scripts/mail-test-server.sh start >"$WORK/server.env"
# shellcheck disable=SC1091
source "$WORK/server.env"

# The mailboxes, one "NAME<TAB>DIRECTORY<TAB>COUNT" line each: INBOX gets half of the messages,
# the others share the rest in the ratio N-1 : N-2 : ... : 1 (the last takes the remainder).
awk -v n="$MAILBOXES" -v count="$COUNT" -v root="$MAIL_TEST_MAILDIR1" 'BEGIN {
  split("Sent Archive Lists Receipts Projects Travel Family Newsletters", names, " ")
  if (n == 1) { printf "INBOX\t%s\t%d\n", root, count; exit }
  inbox = int((count + 1) / 2); rest = count - inbox; weights = (n - 1) * n / 2; given = 0
  printf "INBOX\t%s\t%d\n", root, inbox
  for (k = 1; k < n; k++) {
    name = (k in names) ? names[k] : "Folder" k
    share = (k == n - 1) ? rest - given : int(rest * (n - k) / weights)
    given += share
    printf "%s\t%s/.%s\t%d\n", name, root, name, share
  }
}' >"$WORK/mailboxes.tsv"

if [ "$MAILBOXES" -eq 1 ]; then
  echo "==> Writing $COUNT messages into $MAIL_TEST_USER1's INBOX"
else
  echo "==> Writing $COUNT messages into $MAILBOXES of $MAIL_TEST_USER1's mailboxes" \
    "($(awk -F'\t' '{printf "%s%s %s", (NR > 1 ? ", " : ""), $1, $3}' "$WORK/mailboxes.tsv"))"
fi
python3 - "$WORK/mailboxes.tsv" "$COUNT" <<'PY'
import base64, os, random, sys, time
listing, count = sys.argv[1], int(sys.argv[2])
mailboxes = [line.rstrip("\n").split("\t") for line in open(listing, encoding="utf-8")]
# Which mailbox each message goes to, shuffled by its own generator so that the messages (and,
# with one mailbox, the files) are those of a run with one INBOX.
targets = [index for index, (_, _, n) in enumerate(mailboxes) for _ in range(int(n))]
random.Random(7).shuffle(targets)
folders = []
for name, directory, _ in mailboxes:
    for sub in ("cur", "new", "tmp"):
        os.makedirs(os.path.join(directory, sub), exist_ok=True)
    if name != "INBOX":
        open(os.path.join(directory, "maildirfolder"), "w").close()
    folders.append(os.path.join(directory, "cur"))
rng = random.Random(42)
words = ("meeting report invoice project update schedule review draft budget plan release "
         "question travel photos weekend order shipment contract notes agenda summary").split()
foreign = ["Привет, как дела с проектом", "Отчёт за неделю", "会議の議事録", "Счёт на оплату №",
           "Re: встреча в четверг", "Grüße aus München", "Résumé de la réunion", "주간 보고서"]
names = ["Alice Smith", "Bob Jones", "Иван Петров", "Мария Иванова", "山田太郎", "Carol White",
         "Dmitri Sokolov", "Eve Martin", "Frank Müller", "Grace Lee"]
def encoded(text):
    return "=?UTF-8?B?" + base64.b64encode(text.encode()).decode() + "?="
def address(i):
    name = names[i % len(names)]
    shown = encoded(name) if not name.isascii() else '"' + name + '"'
    return f"{shown} <user{i}@example{i % 17}.test>"
start = time.time() - 3 * 365 * 86400
pid = os.getpid()
for index in range(1, count + 1):
    folder = folders[targets[index - 1]]
    recipients = rng.randint(150, 300) if index % 50 == 0 else rng.randint(1, 3)
    to = ",\r\n ".join(address(rng.randint(0, 10000)) for _ in range(recipients))
    if index % 5 == 0:
        subject = encoded(f"{rng.choice(foreign)} {index}")
    else:
        subject = " ".join(rng.choice(words) for _ in range(rng.randint(3, 9))).capitalize() + f" {index}"
    stamp = start + (index / count) * 3 * 365 * 86400
    date = time.strftime("%a, %d %b %Y %H:%M:%S +0000", time.gmtime(stamp))
    headers = [
        f"From: {address(rng.randint(0, 10000))}",
        f"To: {to}",
        f"Subject: {subject}",
        f"Date: {date}",
        f"Message-ID: <m{index}.{pid}@example.test>",
        "MIME-Version: 1.0",
    ]
    if index % 7 == 0:
        refs = " ".join(f"<m{max(1, index - k)}.{pid}@example.test>" for k in range(1, 6))
        headers += [f"In-Reply-To: <m{index - 1}.{pid}@example.test>", f"References: {refs}"]
    if index % 3 == 0:
        headers.append('Content-Type: multipart/alternative; boundary="b"')
        body = ("--b\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHello.\r\n"
                "--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>Hello.</p>\r\n--b--\r\n")
    else:
        headers.append("Content-Type: text/plain; charset=utf-8")
        body = ("Lorem ipsum dolor sit amet. " * rng.randint(5, 40)) + "\r\n"
    data = ("\r\n".join(headers) + "\r\n\r\n" + body).encode()
    path = os.path.join(folder, f"{int(stamp)}.M{index}P{pid}.measure,S={len(data)}:2,")
    with open(path, "wb") as handle:
        handle.write(data)
    os.utime(path, (stamp, stamp))
PY
MAILDIR_BYTES=0
while IFS=$'\t' read -r _ directory _; do
  MAILDIR_BYTES=$((MAILDIR_BYTES + $(du -sk "$directory/cur" | cut -f1)))
done <"$WORK/mailboxes.tsv"

echo "==> Building the client in release mode (with the test credential store)"
swift build -c release --product mail-app --build-path .build/measure \
  -Xswiftc -DMAIL_APP_TEST_CREDENTIALS >"$WORK/build.log" 2>&1 || {
  cat "$WORK/build.log" >&2
  exit 1
}
CLI="$(swift build -c release --build-path .build/measure --show-bin-path)/mail-app"
DATA="$WORK/data"
export MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE="$WORK/credentials.json"
export NO_COLOR=1
ACCOUNT="$MAIL_TEST_USER1@example.test"
if [ "$TLS" -eq 1 ]; then
  # Every run of the test build then trusts only the server's certificate (and says so on
  # standard error).
  export MAIL_APP_TEST_TRUST_ROOTS_FILE="$MAIL_TEST_TLS_CERT"
  IMAP_PORT=$MAIL_TEST_IMAPS_PORT SECURITY=tls
else
  IMAP_PORT=$MAIL_TEST_IMAP_PORT SECURITY=none
fi

printf '%s\n' "$MAIL_TEST_PASSWORD1" | "$CLI" account add --data-dir "$DATA" \
  --email "$ACCOUNT" --host "$MAIL_TEST_IMAP_HOST" --port "$IMAP_PORT" \
  --security "$SECURITY" --username "$MAIL_TEST_USER1" --password-stdin 2>/dev/null >/dev/null

# Runs `sync` (with any further arguments) under /usr/bin/time; sets SECONDS_TAKEN and
# PEAK_BYTES.
# It runs in the background and is waited for, so that a signal to this script alone (not to
# its process group) is handled at once: the cleanup stops the sync, then the server.
timed_sync() {
  local label=$1
  shift
  # A signal between the start and SYNC_PID=$! is held until SYNC_PID is set, so the cleanup
  # always knows the sync it must stop.
  INTERRUPTED=""
  trap 'INTERRUPTED=130' INT
  trap 'INTERRUPTED=143' TERM
  case "$(uname)" in
  Darwin) /usr/bin/time -l "$CLI" sync --data-dir "$DATA" "$@" >"$WORK/$label.out" 2>"$WORK/$label.time" & ;;
  *) /usr/bin/time -v "$CLI" sync --data-dir "$DATA" "$@" >"$WORK/$label.out" 2>"$WORK/$label.time" & ;;
  esac
  SYNC_PID=$!
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [ -z "$INTERRUPTED" ] || exit "$INTERRUPTED"
  wait "$SYNC_PID" || {
    cat "$WORK/$label.out" "$WORK/$label.time" >&2
    exit 1
  }
  SYNC_PID=""
  case "$(uname)" in
  Darwin)
    SECONDS_TAKEN=$(awk '/ real /{print $1}' "$WORK/$label.time")
    PEAK_BYTES=$(awk '/maximum resident set size/{print $1}' "$WORK/$label.time")
    ;;
  *)
    SECONDS_TAKEN=$(awk -F': ' '/Elapsed \(wall clock\)/{n=split($2,t,":"); s=0; for(i=1;i<=n;i++) s=s*60+t[i]; print s}' "$WORK/$label.time")
    PEAK_BYTES=$(($(awk -F': ' '/Maximum resident set size/{print $2}' "$WORK/$label.time") * 1024))
    ;;
  esac
}

echo "==> First sync"
timed_sync first
FIRST_SECONDS=$SECONDS_TAKEN
FIRST_PEAK=$PEAK_BYTES
echo "==> Second sync (no changes)"
timed_sync second
SECOND_SECONDS=$SECONDS_TAKEN
SECOND_PEAK=$PEAK_BYTES

DB_BYTES=$(find "$DATA" -type f -name 'mail.sqlite*' -exec stat -f %z {} + 2>/dev/null | awk '{s+=$1} END {print s}' ||
  find "$DATA" -type f -name 'mail.sqlite*' -exec stat -c %s {} + | awk '{s+=$1} END {print s}')

echo "==> verify --deep"
VERIFY_STATUS=0
"$CLI" verify --deep --data-dir "$DATA" >"$WORK/verify.out" 2>/dev/null || VERIFY_STATUS=$?
if [ "$MAILBOXES" -eq 1 ]; then
  grep -E '^  INBOX|mailboxes' "$WORK/verify.out" || true
else
  grep -E '^  |mailboxes' "$WORK/verify.out" || true
fi

STORED=$("$CLI" status --json --data-dir "$DATA" 2>/dev/null | awk -F': ' '/"messages"/{gsub(/[^0-9]/,"",$2); print $2; exit}')
mb() { awk -v b="$1" 'BEGIN {printf "%.1f MB", b / 1048576}'; }
rate() { awk -v n="$1" -v s="$2" 'BEGIN {if (s > 0) printf "%.0f", n / s; else print "n/a"}'; }

# Appends one measured number to the run's JSON lines (copied to JSON_PATH at the end).
metric() {
  printf '{"name":"%s.%s","value":%s,"unit":"%s"}\n' "$PROFILE" "$1" "$2" "$3" >>"$WORK/metrics.jsonl"
}
in_mb() { awk -v b="$1" 'BEGIN {printf "%.2f", b / 1048576}'; }
per_s() { awk -v n="$1" -v s="$2" 'BEGIN {printf "%.1f", (s > 0 ? n / s : 0)}'; }
metric server.messages "$COUNT" count
metric server.mailboxes "$MAILBOXES" count
metric server.maildir "$(in_mb $((MAILDIR_BYTES * 1024)))" MB
metric first.wall "$FIRST_SECONDS" s
metric first.rate "$(per_s "$COUNT" "$FIRST_SECONDS")" per_s
metric first.peak_memory "$(in_mb "$FIRST_PEAK")" MB
metric second.wall "$SECOND_SECONDS" s
metric second.peak_memory "$(in_mb "$SECOND_PEAK")" MB
metric database.size "$(in_mb "$DB_BYTES")" MB
metric stored.messages "${STORED:-0}" count

BODIES_FAILED=0
if [ "$BODIES" -eq 1 ]; then
  echo "==> Bodies: retention all, then sync --bodies"
  "$CLI" account set-retention "$ACCOUNT" all --data-dir "$DATA" >/dev/null
  timed_sync bodies --bodies
  BODIES_SECONDS=$SECONDS_TAKEN
  BODIES_PEAK=$PEAK_BYTES
  "$CLI" status --json --data-dir "$DATA" >"$WORK/status.json" 2>/dev/null
  "$CLI" mailboxes --json --data-dir "$DATA" >"$WORK/mailboxes.json" 2>/dev/null
  # Every message's body must be stored: none queued, left for on demand or failed, and in each
  # mailbox as many bodies as messages. Prints "DOWNLOADED BYTES" or the problems.
  python3 - "$WORK/status.json" "$WORK/mailboxes.json" "$COUNT" >"$WORK/bodies.check" <<'PY' || BODIES_FAILED=1
import json, sys
status, mailboxes, count = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), int(sys.argv[3])
bodies = status["accounts"][0]["bodies"]
problems = [f"{key} {bodies[key]}" for key in ("queued", "skippedLarge", "failed") if bodies[key]]
if bodies["downloaded"] != count:
    problems.append(f"{bodies['downloaded']} bodies stored for {count} messages")
for mailbox in mailboxes["accounts"][0]["mailboxes"]:
    if mailbox["bodies"]["downloaded"] != mailbox["messages"]:
        problems.append(f"{mailbox['path']}: {mailbox['bodies']['downloaded']} bodies for "
                        f"{mailbox['messages']} messages")
if problems:
    print("bodies not all stored: " + "; ".join(problems))
    sys.exit(1)
print(bodies["downloaded"], bodies["downloadedBytes"])
PY
  if [ "$BODIES_FAILED" -eq 0 ]; then
    read -r BODIES_STORED BODIES_BYTES <"$WORK/bodies.check"
  else
    cat "$WORK/bodies.check" >&2
    BODIES_STORED=0 BODIES_BYTES=0
  fi
  BODIES_DIR_BYTES=$(($(du -sk "$DATA/MailBodies.noindex" | cut -f1) * 1024))
  metric bodies.wall "$BODIES_SECONDS" s
  metric bodies.rate "$(per_s "$BODIES_STORED" "$BODIES_SECONDS")" per_s
  metric bodies.mb_rate "$(awk -v b="$BODIES_BYTES" -v s="$BODIES_SECONDS" 'BEGIN {printf "%.2f", (s > 0 ? b / 1048576 / s : 0)}')" MB_per_s
  metric bodies.peak_memory "$(in_mb "$BODIES_PEAK")" MB
  metric bodies.downloaded "$BODIES_STORED" count
  metric bodies.downloaded_size "$(in_mb "$BODIES_BYTES")" MB
  metric bodies.directory "$(in_mb "$BODIES_DIR_BYTES")" MB
fi

echo
echo "==> Result ($(uname -sm), $(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -p))"
if [ "$MAILBOXES" -eq 1 ]; then
  echo "messages on the server:   $COUNT (maildir $(mb $((MAILDIR_BYTES * 1024))))"
else
  echo "messages on the server:   $COUNT in $MAILBOXES mailboxes (maildir $(mb $((MAILDIR_BYTES * 1024))))"
fi
echo "messages stored:          $STORED"
if [ "$TLS" -eq 1 ]; then
  echo "connection:               implicit TLS (through the test server's TLS proxy)"
fi
echo "first sync:               ${FIRST_SECONDS}s wall, $(rate "$COUNT" "$FIRST_SECONDS") messages/s, peak memory $(mb "$FIRST_PEAK")"
echo "second sync (no changes): ${SECOND_SECONDS}s wall, peak memory $(mb "$SECOND_PEAK")"
echo "database size:            $(mb "$DB_BYTES")"
if [ "$BODIES" -eq 1 ]; then
  echo "sync --bodies:            ${BODIES_SECONDS}s wall, $(rate "$BODIES_STORED" "$BODIES_SECONDS") bodies/s," \
    "$(awk -v b="$BODIES_BYTES" -v s="$BODIES_SECONDS" 'BEGIN {printf "%.2f", (s > 0 ? b / 1048576 / s : 0)}') MB/s," \
    "peak memory $(mb "$BODIES_PEAK")"
  echo "bodies stored:            $BODIES_STORED of $COUNT ($(mb "$BODIES_BYTES") raw; bodies directory $(mb "$BODIES_DIR_BYTES"))"
fi
echo "verify --deep exit:       $VERIFY_STATUS"
[ "$VERIFY_STATUS" -eq 0 ] || exit 1
[ "$BODIES_FAILED" -eq 0 ] || exit 1
if [ -n "$JSON_PATH" ]; then
  cat "$WORK/metrics.jsonl" >>"$JSON_PATH"
fi

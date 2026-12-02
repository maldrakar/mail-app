#!/usr/bin/env bash
# Speed measurement of a first sync through the command-line client (stage 1, piece 6).
#
# Usage: scripts/measure-first-sync.sh [COUNT]        (default COUNT: 50000)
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
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
COUNT="${1:-50000}"
case "$COUNT" in
'' | *[!0-9]*) echo "usage: $0 [COUNT]" >&2; exit 64 ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/measure.XXXXXX")
MAIL_TEST_SERVER_DIR=""
cleanup() {
  local status=$?
  trap - EXIT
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

echo "==> Writing $COUNT messages into $MAIL_TEST_USER1's INBOX"
python3 - "$MAIL_TEST_MAILDIR1/cur" "$COUNT" <<'PY'
import base64, os, random, sys, time
folder, count = sys.argv[1], int(sys.argv[2])
os.makedirs(folder, exist_ok=True)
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
MAILDIR_BYTES=$(du -sk "$MAIL_TEST_MAILDIR1/cur" | cut -f1)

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

printf '%s\n' "$MAIL_TEST_PASSWORD1" | "$CLI" account add --data-dir "$DATA" \
  --email "$MAIL_TEST_USER1@example.test" --host "$MAIL_TEST_IMAP_HOST" --port "$MAIL_TEST_IMAP_PORT" \
  --security none --username "$MAIL_TEST_USER1" --password-stdin 2>/dev/null >/dev/null

# Runs `sync` under /usr/bin/time; sets SECONDS_TAKEN and PEAK_BYTES.
timed_sync() {
  local label=$1
  case "$(uname)" in
  Darwin) /usr/bin/time -l "$CLI" sync --data-dir "$DATA" >"$WORK/$label.out" 2>"$WORK/$label.time" ;;
  *) /usr/bin/time -v "$CLI" sync --data-dir "$DATA" >"$WORK/$label.out" 2>"$WORK/$label.time" ;;
  esac || {
    cat "$WORK/$label.out" "$WORK/$label.time" >&2
    exit 1
  }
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
grep -E '^  INBOX|mailboxes' "$WORK/verify.out" || true

STORED=$("$CLI" status --json --data-dir "$DATA" 2>/dev/null | awk -F': ' '/"messages"/{gsub(/[^0-9]/,"",$2); print $2; exit}')
mb() { awk -v b="$1" 'BEGIN {printf "%.1f MB", b / 1048576}'; }
rate() { awk -v n="$1" -v s="$2" 'BEGIN {if (s > 0) printf "%.0f", n / s; else print "n/a"}'; }

echo
echo "==> Result ($(uname -sm), $(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -p))"
echo "messages on the server:   $COUNT (maildir $(mb $((MAILDIR_BYTES * 1024))))"
echo "messages stored:          $STORED"
echo "first sync:               ${FIRST_SECONDS}s wall, $(rate "$COUNT" "$FIRST_SECONDS") messages/s, peak memory $(mb "$FIRST_PEAK")"
echo "second sync (no changes): ${SECOND_SECONDS}s wall, peak memory $(mb "$SECOND_PEAK")"
echo "database size:            $(mb "$DB_BYTES")"
echo "verify --deep exit:       $VERIFY_STATUS"
[ "$VERIFY_STATUS" -eq 0 ] || exit 1

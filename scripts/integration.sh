#!/usr/bin/env bash
# Entry point for checks that need a real mail server (IMAP and SMTP submission). Not part of
# scripts/check.sh.
#
# Starts a throwaway Dovecot with scripts/mail-test-server.sh (needs `brew install dovecot`), runs the
# checks below against it, stops it, and fails if any check fails or if a process of this run's server
# is left behind. Cleans up on failure and on Ctrl-C. Several copies can run at the same time.
#
# Later pieces add Swift integration tests in the marked section; they read the MAIL_TEST_* variables
# exported here (see the top of scripts/mail-test-server.sh for their meaning).
#
# Exit status: 0 only if every check ran and passed and the server was stopped cleanly; 1 on a
# failure; 129, 130 or 143 when interrupted by SIGHUP, SIGINT or SIGTERM (the server is still stopped).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
SERVER=scripts/mail-test-server.sh
REQUIRED_CAPABILITIES="IMAP4rev1 CONDSTORE QRESYNC IDLE SPECIAL-USE UIDPLUS MOVE ENABLE"

WORK=""
MAIL_TEST_SERVER_DIR=""
FAILED=0
COMPLETED=0
INTERRUPTED=""

log() { echo "==> $*"; }

fail() {
  echo "FAIL: $*" >&2
  if [ -n "$MAIL_TEST_SERVER_DIR" ] && [ -f "$MAIL_TEST_SERVER_DIR/log/dovecot.log" ]; then
    echo "---- last 40 lines of the Dovecot log ----" >&2
    tail -n 40 "$MAIL_TEST_SERVER_DIR/log/dovecot.log" >&2 || true
  fi
  FAILED=1
  exit 1
}

leftover_processes() {
  local name
  name=$(basename "$1")
  # Dovecot's master and the Python helpers (TLS proxies, STARTTLS front, SMTP relay) name the run
  # directory in their command lines; Dovecot's children carry the
  # instance name (dovecot-mailtest-<dir name>/<service>) in their process title.
  pgrep -fl "$name/" || true
}

cleanup() {
  local status=$? leftovers
  trap - EXIT
  trap '' INT TERM HUP
  # Interrupted right after `start` finished but before its output was read: stop that server too.
  if [ -z "$MAIL_TEST_SERVER_DIR" ] && [ -n "$WORK" ] && [ -s "$WORK/server.env" ]; then
    # shellcheck disable=SC1091
    MAIL_TEST_SERVER_DIR=$( (source "$WORK/server.env" >/dev/null 2>&1 || true; printf '%s' "${MAIL_TEST_SERVER_DIR:-}"))
  fi
  if [ -n "$MAIL_TEST_SERVER_DIR" ]; then
    log "Stopping the server"
    "$SERVER" stop "$MAIL_TEST_SERVER_DIR" || status=1
    leftovers=$(leftover_processes "$MAIL_TEST_SERVER_DIR")
    if [ -n "$leftovers" ]; then
      echo "FAIL: server processes left behind:" >&2
      echo "$leftovers" >&2
      [ "$status" -ne 0 ] || status=1
    fi
  fi
  [ -z "$WORK" ] || rm -rf "$WORK"
  if [ -n "$INTERRUPTED" ]; then
    echo "Integration checks INTERRUPTED by SIG$INTERRUPTED (exit $status); not all checks ran" >&2
  elif [ "$status" -eq 0 ] && [ "$FAILED" -eq 0 ] && [ "$COMPLETED" -eq 1 ]; then
    log "Integration checks passed"
  else
    [ "$status" -ne 0 ] || status=1
    echo "Integration checks FAILED (exit $status)" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'INTERRUPTED=INT; echo "Interrupted" >&2; exit 130' INT
trap 'INTERRUPTED=TERM; echo "Terminated" >&2; exit 143' TERM
trap 'INTERRUPTED=HUP; echo "Hangup" >&2; exit 129' HUP

WORK=$(mktemp -d "${TMPDIR:-/tmp}/integration.XXXXXX")

find_openssl() {
  local candidate
  for candidate in "$(brew --prefix openssl@3 2>/dev/null)/bin/openssl" "$(command -v openssl || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

# Prerequisites of the checks below, one message each; the server script checks its own.
missing=0
if ! command -v curl >/dev/null 2>&1; then
  echo "integration: curl is required but was not found on PATH" >&2
  missing=1
fi
if ! OPENSSL=$(find_openssl); then
  echo "integration: no openssl binary found. Install it with: brew install openssl@3" >&2
  missing=1
fi
[ "$missing" -eq 0 ] || fail "missing prerequisites (see above)"

log "Starting the test mail server"
"$SERVER" start >"$WORK/server.env" || fail "the test mail server did not start (diagnostics above)"
# shellcheck disable=SC1091
source "$WORK/server.env" # sets and exports the MAIL_TEST_* variables
log "Server at $MAIL_TEST_IMAP_HOST: IMAP $MAIL_TEST_IMAP_PORT, IMAPS $MAIL_TEST_IMAPS_PORT ($MAIL_TEST_SERVER_DIR)"

PLAIN_URL="imap://$MAIL_TEST_IMAP_HOST:$MAIL_TEST_IMAP_PORT"
ALICE="$MAIL_TEST_USER1:$MAIL_TEST_PASSWORD1"
BOB="$MAIL_TEST_USER2:$MAIL_TEST_PASSWORD2"

log "Smoke: CAPABILITY after LOGIN advertises $REQUIRED_CAPABILITIES"
curl -sS --max-time 10 -u "$ALICE" -X CAPABILITY "$PLAIN_URL/" >"$WORK/capability" ||
  fail "CAPABILITY over plaintext IMAP failed"
for capability in $REQUIRED_CAPABILITIES; do
  grep -qw -- "$capability" "$WORK/capability" ||
    fail "capability $capability missing; server sent: $(cat "$WORK/capability")"
done

log "Smoke: LIST returns Drafts, Sent, Trash and Junk with SPECIAL-USE flags"
curl -sS --max-time 10 -u "$ALICE" -X 'LIST "" "*" RETURN (SPECIAL-USE)' "$PLAIN_URL/" >"$WORK/list" ||
  fail "LIST failed"
for mailbox in Drafts Sent Trash Junk; do
  grep -q "(\\\\$mailbox) \"/\" $mailbox" "$WORK/list" ||
    fail "mailbox $mailbox with \\$mailbox missing; server sent: $(cat "$WORK/list")"
done

log "Smoke: APPEND a message to INBOX and read it back"
marker="integration-$$-$RANDOM"
printf 'From: Alice <alice@example.test>\r\nTo: Bob <bob@example.test>\r\nSubject: %s\r\nMessage-ID: <%s@example.test>\r\nDate: Mon, 30 Nov 2026 12:00:00 +0000\r\n\r\nHello from %s.\r\n' \
  "$marker" "$marker" "$marker" >"$WORK/message.eml"
curl -sS --max-time 10 -u "$ALICE" -T "$WORK/message.eml" "$PLAIN_URL/INBOX" || fail "APPEND failed"
curl -sS --max-time 10 -u "$ALICE" "$PLAIN_URL/INBOX;UID=1" >"$WORK/fetched.eml" || fail "UID FETCH failed"
grep -q "Subject: $marker" "$WORK/fetched.eml" || fail "fetched message differs: $(cat "$WORK/fetched.eml")"
grep -q "Hello from $marker" "$WORK/fetched.eml" || fail "fetched body differs: $(cat "$WORK/fetched.eml")"

log "Smoke: the second user's INBOX is separate and empty"
curl -sS --max-time 10 -u "$BOB" -X 'EXAMINE INBOX' "$PLAIN_URL/" >"$WORK/bob" || fail "EXAMINE as bob failed"
grep -q '^\* 0 EXISTS' "$WORK/bob" || fail "bob's INBOX is not empty: $(cat "$WORK/bob")"

log "Smoke: IMAPS with the per-run self-signed certificate (verified), LOGIN, then EXAMINE"
# Commands go in separate writes after LOGIN has completed: pipelining them all would hide a server
# that breaks the session after LOGIN (Dovecot's own TLS on macOS does; see mail-test-server.sh).
{
  printf 'a LOGIN %s %s\r\n' "$MAIL_TEST_USER1" "$MAIL_TEST_PASSWORD1"
  sleep 0.5
  printf 'b EXAMINE INBOX\r\n'
  sleep 0.5
  printf 'c LOGOUT\r\n'
  sleep 0.5
} |
  "$OPENSSL" s_client -quiet -verify_return_error -CAfile "$MAIL_TEST_TLS_CERT" -verify_hostname localhost \
    -connect "$MAIL_TEST_IMAP_HOST:$MAIL_TEST_IMAPS_PORT" >"$WORK/tls" 2>"$WORK/tls.err" ||
  fail "TLS session failed: $(cat "$WORK/tls.err" "$WORK/tls")"
grep -q '^\* 1 EXISTS' "$WORK/tls" || fail "IMAPS session did not see the appended message: $(cat "$WORK/tls")"
grep -q '^b OK' "$WORK/tls" || fail "EXAMINE over IMAPS failed: $(cat "$WORK/tls")"

# ---- Swift integration tests go here (later pieces). ----

log "Swift: MailIMAPIntegrationTests against this server"
# Fails if the suite is skipped (it must run here: the MAIL_TEST_* variables are exported above).
swift test --filter MailIMAPIntegrationTests 2>&1 | tee "$WORK/swift-imap.log" ||
  fail "MailIMAPIntegrationTests failed (output above)"
grep -E '^(✔|✘) Test run with [0-9]+ tests? ' "$WORK/swift-imap.log" | grep -q '^✔' ||
  fail "MailIMAPIntegrationTests did not report a passing run"
if grep -q 'skipped' "$WORK/swift-imap.log"; then
  fail "MailIMAPIntegrationTests were skipped although the server is running"
fi

# A separate run, not one filter for both: each suite kills the server's IMAP sessions in one of
# its tests, which must not hit the other suite's connections.
log "Swift: MailProviderIntegrationTests against this server"
swift test --filter MailProviderIntegrationTests 2>&1 | tee "$WORK/swift-provider.log" ||
  fail "MailProviderIntegrationTests failed (output above)"
grep -E '^(✔|✘) Test run with [0-9]+ tests? ' "$WORK/swift-provider.log" | grep -q '^✔' ||
  fail "MailProviderIntegrationTests did not report a passing run"
if grep -q 'skipped' "$WORK/swift-provider.log"; then
  fail "MailProviderIntegrationTests were skipped although the server is running"
fi

# After the provider suite, in a run of its own for the same reason. It syncs every mailbox the
# earlier suites left in both accounts, and prints a TIMING line for the first sync.
log "Swift: MailEngineIntegrationTests against this server"
swift test --filter MailEngineIntegrationTests 2>&1 | tee "$WORK/swift-engine.log" ||
  fail "MailEngineIntegrationTests failed (output above)"
grep -E '^(✔|✘) Test run with [0-9]+ tests? ' "$WORK/swift-engine.log" | grep -q '^✔' ||
  fail "MailEngineIntegrationTests did not report a passing run"
if grep -q 'skipped' "$WORK/swift-engine.log"; then
  fail "MailEngineIntegrationTests were skipped although the server is running"
fi

# The command-line client as a subprocess, after the engine suite. It runs a build of the
# executable made with -DMAIL_APP_TEST_CREDENTIALS, in a build path of its own: normal builds,
# debug and release, do not contain the test credential store. With that flag the executable keeps
# secrets in a test credential file in a temporary directory, never in the Keychain (see
# Sources/MailCLI/InsecureTestCredentialStore.swift). The store's unit tests exist only in that
# build, so they run here too.
log "Swift: the test credential store and MailCLIIntegrationTests (the built executable)"
TEST_BUILD=(--build-path .build/test-credentials -Xswiftc -DMAIL_APP_TEST_CREDENTIALS)
swift build "${TEST_BUILD[@]}" --product mail-app ||
  fail "building the mail-app executable with the test credential store failed"
MAIL_APP_CLI="$(swift build "${TEST_BUILD[@]}" --show-bin-path)/mail-app"
export MAIL_APP_CLI
swift test "${TEST_BUILD[@]}" --filter 'InsecureTestCredentialStoreTests|MailCLIIntegrationTests' \
  2>&1 | tee "$WORK/swift-cli.log" ||
  fail "MailCLIIntegrationTests or the test credential store tests failed (output above)"
grep -E '^(✔|✘) Test run with [0-9]+ tests? ' "$WORK/swift-cli.log" | grep -q '^✔' ||
  fail "MailCLIIntegrationTests did not report a passing run"
grep -q 'InsecureTestCredentialStoreTests' "$WORK/swift-cli.log" ||
  fail "the test credential store tests did not run"
if grep -q 'skipped' "$WORK/swift-cli.log"; then
  fail "MailCLIIntegrationTests were skipped although the server is running"
fi

# Submission, last: it delivers messages to bob's INBOX, which the Swift suites above must not see.
# Python's smtplib and imaplib only (standard library); see the top of mail-test-server.sh for the
# behaviour checked here.
log "Submission: send to bob over the plaintext, implicit-TLS and STARTTLS ports and with BDAT;" \
  "a wrong password, an unknown recipient and an oversized message are refused"
python3 -I - "submission-$$-$RANDOM" >"$WORK/submission.log" 2>&1 <<'PY' ||
import base64
import imaplib
import os
import smtplib
import ssl
import sys

env = os.environ
HOST = env["MAIL_TEST_SMTP_HOST"]
MAX_SIZE = int(env["MAIL_TEST_SMTP_MAX_SIZE"])
USER, PASSWORD, SENDER = env["MAIL_TEST_USER1"], env["MAIL_TEST_PASSWORD1"], env["MAIL_TEST_ADDRESS1"]
RECIPIENT = env["MAIL_TEST_ADDRESS2"]
PORTS = {
    "plain": int(env["MAIL_TEST_SMTP_PORT"]),
    "smtps": int(env["MAIL_TEST_SMTPS_PORT"]),
    "starttls": int(env["MAIL_TEST_SMTP_STARTTLS_PORT"]),
}
TLS = ssl.create_default_context(cafile=env["MAIL_TEST_TLS_CERT"])  # verifies 127.0.0.1 too
MARKER = sys.argv[1]
# A line starting with a dot, one that is only a dot, and 8-bit (UTF-8) text.
BODY = (
    b"First line.\r\n.A line starting with a dot\r\n..Two dots\r\n.\r\n"
    b"K\xc3\xa4se, \xe2\x82\xac and \xe6\x97\xa5\xe6\x9c\xac: an 8-bit line\r\nLast line.\r\n"
)


def check(condition, what):
    if not condition:
        sys.exit("FAIL: " + what)


def connect(form):
    """A session on the port FORM, after EHLO (and STARTTLS), not yet authenticated."""
    if form == "smtps":
        session = smtplib.SMTP_SSL(HOST, PORTS[form], timeout=30, context=TLS)
    else:
        session = smtplib.SMTP(HOST, PORTS[form], timeout=30)
    code, reply = session.ehlo("[127.0.0.1]")
    check(code == 250, "%s: EHLO [127.0.0.1] refused: %r" % (form, reply))
    if form == "starttls":
        check(session.has_extn("starttls") and not session.has_extn("auth"),
              "starttls: EHLO before TLS must offer STARTTLS and not AUTH: %r" % reply)
        code, reply = session.starttls(context=TLS)
        check(code == 220, "starttls: STARTTLS refused: %r" % reply)
        code, reply = session.ehlo("[127.0.0.1]")
        check(code == 250 and not session.has_extn("starttls"),
              "starttls: EHLO after TLS: %r" % reply)
    for extension in ("auth", "8bitmime", "enhancedstatuscodes", "chunking"):
        check(session.has_extn(extension), "%s: %s not offered: %r" % (form, extension, reply))
    check(session.esmtp_features.get("size") == str(MAX_SIZE),
          "%s: SIZE is not %d: %r" % (form, MAX_SIZE, reply))
    return session


def message(subject, body):
    return (
        "From: Alice <%s>\r\nTo: Bob <%s>\r\nSubject: %s\r\nMessage-ID: <%s@example.test>\r\n"
        "Date: Mon, 30 Nov 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
        "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
        % (SENDER, RECIPIENT, subject, subject)
    ).encode("ascii") + body


sent = []
for form in ("plain", "smtps", "starttls"):
    subject = "%s-%s" % (MARKER, form)
    session = connect(form)
    session.login(USER, PASSWORD)
    refused = session.sendmail(SENDER, [RECIPIENT], message(subject, BODY), ["BODY=8BITMIME"])
    check(not refused, "%s: recipient refused: %r" % (form, refused))
    session.quit()
    sent.append(subject)
    print("ok: sent over %s" % form)

# BDAT in two chunks (neither dot-stuffed nor ended by a dot line).
subject = "%s-bdat" % MARKER
data = message(subject, BODY)
session = connect("plain")
session.login(USER, PASSWORD)
check(session.mail(SENDER, ["BODY=8BITMIME"])[0] == 250, "bdat: MAIL refused")
check(session.rcpt(RECIPIENT)[0] == 250, "bdat: RCPT refused")
half = len(data) // 2
session.send(b"BDAT %d\r\n" % half + data[:half])
code, reply = session.getreply()
check(code == 250, "bdat: first chunk refused: %d %r" % (code, reply))
session.send(b"BDAT %d LAST\r\n" % (len(data) - half) + data[half:])
code, reply = session.getreply()
check(code == 250, "bdat: last chunk refused: %d %r" % (code, reply))
session.quit()
sent.append(subject)
print("ok: sent with BDAT")

# STARTTLS resets the session (RFC 3207 4.2): until EHLO comes again, AUTH, MAIL and a second
# STARTTLS are refused; after it the same session works. Its message has a line of 65,536 bytes
# followed by a dot, which the relay and the STARTTLS front read in pieces: the dot must not end
# the data.
# (SEARCH matches substrings: no subject may contain another.)
subject = "%s-reset" % MARKER
long_body = BODY + b"x" * 65536 + b".\r\n" + b"After the long line.\r\n"
session = smtplib.SMTP(HOST, PORTS["starttls"], timeout=30)
session.ehlo("[127.0.0.1]")
check(session.starttls(context=TLS)[0] == 220, "starttls-reset: STARTTLS refused")
plain = base64.b64encode(("\0%s\0%s" % (USER, PASSWORD)).encode("utf-8")).decode("ascii")
for line in ("AUTH PLAIN " + plain, "MAIL FROM:<%s>" % SENDER, "STARTTLS"):
    code, reply = session.docmd(line)
    check(code == 503, "starttls-reset: %s before the new EHLO: expected 503, got %d %r"
          % (line.split()[0], code, reply))
code, reply = session.ehlo("[127.0.0.1]")
check(code == 250 and session.has_extn("auth"), "starttls-reset: EHLO after TLS: %r" % reply)
code, reply = session.docmd("STARTTLS")
check(code == 503, "starttls-reset: second STARTTLS: expected 503, got %d %r" % (code, reply))
session.login(USER, PASSWORD)
refused = session.sendmail(SENDER, [RECIPIENT], message(subject, long_body), ["BODY=8BITMIME"])
check(not refused, "starttls-reset: recipient refused: %r" % refused)
session.quit()
print("ok: after STARTTLS, AUTH, MAIL and STARTTLS are refused until EHLO; then the session works")

# Refusals.
session = connect("plain")
session.user, session.password = USER, PASSWORD + "-wrong"
try:
    session.auth("PLAIN", session.auth_plain)
    check(False, "a wrong password was accepted")
except smtplib.SMTPAuthenticationError as error:
    check(error.smtp_code == 535,
          "wrong password: expected 535, got %d %r" % (error.smtp_code, error.smtp_error))
print("ok: wrong password refused at AUTH")
session.close()

session = connect("plain")
session.login(USER, PASSWORD)
check(session.mail(SENDER)[0] == 250, "MAIL refused")
code, reply = session.rcpt("nobody@example.test")
check(code == 550, "unknown recipient: expected 550 at RCPT, got %d %r" % (code, reply))
print("ok: unknown recipient refused at RCPT")
session.rset()


def sized(subject, size):
    head = message(subject, b"")
    return head + b"x" * (size - len(head) - 2) + b"\r\n"


code, reply = session.mail(SENDER, ["SIZE=%d" % (MAX_SIZE + 1)])
check(code == 552, "oversized with SIZE=: expected 552 at MAIL, got %d %r" % (code, reply))
session.rset()
check(session.mail(SENDER)[0] == 250 and session.rcpt(RECIPIENT)[0] == 250, "MAIL or RCPT refused")
code, reply = session.data(sized("%s-oversized" % MARKER, MAX_SIZE + 1))
check(code == 552, "oversized without SIZE=: expected 552 after DATA, got %d %r" % (code, reply))
session.rset()
subject = "%s-largest" % MARKER
check(session.mail(SENDER)[0] == 250 and session.rcpt(RECIPIENT)[0] == 250, "MAIL or RCPT refused")
code, reply = session.data(sized(subject, MAX_SIZE))
check(code == 250, "a message of exactly the size limit was refused: %d %r" % (code, reply))
session.quit()
print("ok: oversized message refused at MAIL (SIZE=) and after DATA; the largest allowed accepted")

# Every message arrived in bob's INBOX once, its body byte for byte; the oversized one did not.
imap = imaplib.IMAP4(env["MAIL_TEST_IMAP_HOST"], int(env["MAIL_TEST_IMAP_PORT"]), timeout=30)
imap.login(env["MAIL_TEST_USER2"], env["MAIL_TEST_PASSWORD2"])
imap.select("INBOX", readonly=True)


def find(subject):
    status, data = imap.uid("SEARCH", None, "HEADER", "Subject", '"%s"' % subject)
    check(status == "OK", "SEARCH failed: %r" % data)
    return data[0].split()


for subject in sent:
    uids = find(subject)
    check(len(uids) == 1, "%s: expected one message in bob's INBOX, found %d" % (subject, len(uids)))
    status, data = imap.uid("FETCH", uids[0], "(BODY.PEEK[TEXT])")
    check(status == "OK", "FETCH failed: %r" % data)
    check(data[0][1] == BODY, "%s: body differs: %r" % (subject, data[0][1]))
uids = find("%s-reset" % MARKER)
check(len(uids) == 1, "the message with the long line: expected one, found %d" % len(uids))
status, data = imap.uid("FETCH", uids[0], "(BODY.PEEK[TEXT])")
check(status == "OK" and data[0][1] == long_body, "the message with the long line differs")
check(len(find("%s-largest" % MARKER)) == 1, "the largest allowed message did not arrive")
check(not find("%s-oversized" % MARKER), "the oversized message arrived")
imap.logout()
print("ok: %d messages arrived in bob's INBOX with their bodies intact" % len(sent))
PY
  fail "submission checks failed: $(cat "$WORK/submission.log")"
cat "$WORK/submission.log"

log "All server-backed checks ran"
COMPLETED=1

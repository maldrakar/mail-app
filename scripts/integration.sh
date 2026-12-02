#!/usr/bin/env bash
# Entry point for checks that need a real IMAP server. Not part of scripts/check.sh.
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
  # Dovecot's master and the TLS proxy name the run directory; Dovecot's children carry the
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

log "All server-backed checks ran"
COMPLETED=1

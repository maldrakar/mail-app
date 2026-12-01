#!/usr/bin/env bash
# Shows why native-tls (Apple Security.framework) rejects the harness certificate: Apple requires
# extendedKeyUsage=serverAuth on TLS server certificates. Starts a server, runs the connect check,
# then swaps in a certificate with that EKU, reloads Dovecot, and runs the check again.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
exe=$("$here/build.sh" | tail -n 1)
env_file=$(mktemp)
"$repo/scripts/mail-test-server.sh" start >"$env_file"
set -a
# shellcheck disable=SC1090
source "$env_file"
set +a
trap '"$repo/scripts/mail-test-server.sh" stop "$MAIL_TEST_SERVER_DIR"; rm -f "$env_file"' EXIT
export EVAL_CTL="$here/../server-ctl.sh $MAIL_TEST_SERVER_DIR"

echo "== harness certificate (no extendedKeyUsage)"
"$exe" connect 2>&1 | grep -E 'connect-tls|CHECK connect ' || true

openssl=$(brew --prefix openssl@3)/bin/openssl
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" -addext "extendedKeyUsage=serverAuth" \
  -keyout "$MAIL_TEST_SERVER_DIR/tls/key.pem" -out "$MAIL_TEST_SERVER_DIR/tls/cert.pem" 2>/dev/null
"$(brew --prefix dovecot)/sbin/dovecot" -c "$MAIL_TEST_DOVECOT_CONF" reload
sleep 1
echo "== certificate with extendedKeyUsage=serverAuth"
"$exe" connect 2>&1 | grep -E 'connect-tls|CHECK connect ' || true

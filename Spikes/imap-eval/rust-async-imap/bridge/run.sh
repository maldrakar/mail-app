#!/usr/bin/env bash
# End-to-end proof that Swift can call async Rust (async-imap) through UniFFI on macOS:
# builds the Rust static library, generates Swift bindings with a local uniffi-bindgen, compiles a
# Swift executable against them, runs it against a fresh test server with the INBOX fixtures, and
# prints sizes. Nothing is installed globally.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../../.." && pwd)"
cd "$here"

echo "== cargo build --release (staticlib + cdylib)"
cargo build --release 2>&1 | tail -n 1
echo "== uniffi-bindgen (local crate)"
cargo build --release --manifest-path bindgen/Cargo.toml 2>&1 | tail -n 1
rm -rf generated swift-out
bindgen/target/release/uniffi-bindgen generate --library target/release/libimap_bridge.dylib \
  --language swift --out-dir generated
mkdir -p swift-out
# Clang expects the module map under this name when passed explicitly.
cp generated/imap_bridgeFFI.modulemap generated/module.modulemap

echo "== swiftc (Swift 6 language mode), static link"
swiftc -O -swift-version 6 -module-name BridgeDemo \
  -Xcc -fmodule-map-file="$here/generated/module.modulemap" -I "$here/generated" \
  generated/imap_bridge.swift swift/main.swift \
  "$here/target/release/libimap_bridge.a" -framework Security -framework CoreFoundation \
  -Xlinker -dead_strip -o swift-out/bridge-demo 2>&1 | grep -E "error|warning" | sort | uniq -c | head -n 20 || true

echo "== baseline Swift executable (Foundation only) for the size delta"
printf 'import Foundation\nprint(ProcessInfo.processInfo.environment.count)\n' >swift-out/baseline.swift
swiftc -O swift-out/baseline.swift -o swift-out/baseline
strip -x -o swift-out/bridge-demo.stripped swift-out/bridge-demo
strip -x -o swift-out/baseline.stripped swift-out/baseline

env_file=$(mktemp)
"$repo/scripts/mail-test-server.sh" start >"$env_file"
set -a
# shellcheck disable=SC1090
source "$env_file"
set +a
trap '"$repo/scripts/mail-test-server.sh" stop "$MAIL_TEST_SERVER_DIR"; rm -f "$env_file"' EXIT
python3 -I "$here/../../fixtures.py" "$MAIL_TEST_MAILDIR1" "$MAIL_TEST_MAILDIR2"
# Index INBOX first so the cancellation test measures the scan, not Dovecot's first indexing.
"$repo/scripts/mail-test-server.sh" doveadm "$MAIL_TEST_SERVER_DIR" mailbox status -u alice messages INBOX

echo "== run"
swift-out/bridge-demo

echo "== sizes (bytes)"
stat -f '%z %N' target/release/libimap_bridge.a target/release/libimap_bridge.dylib \
  swift-out/bridge-demo swift-out/bridge-demo.stripped swift-out/baseline.stripped

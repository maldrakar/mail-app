#!/usr/bin/env bash
# Builds the async-imap evaluation program; prints the executable path last (see ../run.sh).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cargo build --release --manifest-path "$here/Cargo.toml" >&2
echo "$here/target/release/imap-eval"

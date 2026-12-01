#!/usr/bin/env bash
# Builds the swift-nio-imap evaluation program (release) and prints the executable path last.
# The package lives in pkg/: a root package directory named swift-nio-imap shares its identity
# with the dependency, and SwiftPM then silently skips the dependency.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pkg"
swift build -c release --package-path "$here" >&2
echo "$(swift build -c release --package-path "$here" --show-bin-path)/nio-imap-eval"

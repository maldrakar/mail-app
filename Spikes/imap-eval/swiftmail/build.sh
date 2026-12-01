#!/usr/bin/env bash
# Builds the SwiftMail evaluation program (release) and prints its path as the last stdout line.
# The package lives in pkg/ because a root package directory named "swiftmail" would clash with the
# identity of the SwiftMail dependency.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
swift build -c release --package-path "$here/pkg" >&2
echo "$(swift build -c release --package-path "$here/pkg" --show-bin-path)/SwiftMailEval"

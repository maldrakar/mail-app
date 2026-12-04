#!/usr/bin/env bash
# The single validation entry point: local runs, the agent test gate and CI all run this script.
# New validations are added here as further steps.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> [1/4] Format lint: swift format lint --strict"
swift format lint --strict --recursive Package.swift Sources Tests App

# The Xcode project of the app resolves the package's dependencies from a copy of
# Package.resolved; it must pin the versions `swift test` tests.
echo "==> [2/4] The app's Package.resolved matches the package's"
app_resolved=App/MailApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
if ! cmp -s Package.resolved "$app_resolved"; then
  echo "error: $app_resolved differs from Package.resolved." >&2
  echo "After changing the package's dependencies, copy Package.resolved there:" >&2
  echo "  cp Package.resolved $app_resolved" >&2
  exit 1
fi

echo "==> [3/4] Build: swift build"
swift build

echo "==> [4/4] Test: swift test"
swift test

echo "==> All checks passed"

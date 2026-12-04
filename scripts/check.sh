#!/usr/bin/env bash
# The single validation entry point: local runs, the agent test gate and CI all run this script.
# New validations are added here as further steps.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> [1/3] Format lint: swift format lint --strict"
swift format lint --strict --recursive Package.swift Sources Tests App

echo "==> [2/3] Build: swift build"
swift build

echo "==> [3/3] Test: swift test"
swift test

echo "==> All checks passed"

#!/usr/bin/env bash
# Runs a command until it succeeds: at most 4 attempts, 30, 60, then 120 seconds apart. CI
# resolves the package dependencies with it in a step of its own before building, so that a
# short outage of the clones from GitHub does not fail the job. Not for scripts/check.sh,
# which never retries or waits.
#
# Usage: scripts/retry.sh <command> [<argument>...]
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 <command> [<argument>...]" >&2
  exit 2
fi

pauses=(30 60 120)
attempt=1
while true; do
  "$@"
  status=$?
  if [ "$status" -eq 0 ]; then
    exit 0
  fi
  if [ "$attempt" -gt "${#pauses[@]}" ]; then
    echo "error: '$*' failed $attempt times; the last exit status was $status" >&2
    exit "$status"
  fi
  pause=${pauses[$((attempt - 1))]}
  echo "'$*' failed with exit status $status (attempt $attempt); retrying in $pause s" >&2
  sleep "$pause"
  attempt=$((attempt + 1))
done

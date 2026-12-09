#!/usr/bin/env bash
# Runs every test target of the package in its own process, each with its own time limit, so a
# target that hangs is named and the others still report. Usage: scripts/ci-test-targets.sh [seconds]
set -uo pipefail
limit="${1:-900}"
targets="$(swift package describe --type json | python3 -c '
import json, sys
print("\n".join(t["name"] for t in json.load(sys.stdin)["targets"] if t["type"] == "test"))
')"
swift build --build-tests
failed=()
for target in $targets; do
  echo "::group::$target"
  start=$SECONDS
  # perl alarm: macOS runners have no GNU timeout.
  perl -e 'alarm shift; exec @ARGV' "$limit" swift test --skip-build --filter "^${target}\." 
  status=$?
  echo "$target finished with status $status in $((SECONDS - start)) s"
  echo "::endgroup::"
  if [[ $status -ne 0 ]]; then
    [[ $status -eq 142 ]] && echo "::error::$target did not finish within ${limit} s"
    failed+=("$target")
  fi
done
if (( ${#failed[@]} )); then
  echo "::error::Failed test targets: ${failed[*]}"
  exit 1
fi

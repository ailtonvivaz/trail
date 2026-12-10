#!/usr/bin/env bash
# Runs every test target of the package in its own process, each with its own time limit, so a
# target that hangs is named and the others still report. Past the limit, every thread of the
# hung test process goes to the log (`sample`) before it is killed, so the log shows what holds it.
# The targets named in SERIAL_TEST_TARGETS (space-separated) run one test at a time.
# Usage: scripts/ci-test-targets.sh [seconds] [swift test arguments, e.g. --skip <regex>]
set -uo pipefail
limit="${1:-300}"
shift || true
extra=("$@")
targets="$(swift package describe --type json | python3 -c '
import json, sys
print("\n".join(t["name"] for t in json.load(sys.stdin)["targets"] if t["type"] == "test"))
')"
swift build --build-tests
failed=()
for target in $targets; do
  echo "::group::$target"
  start=$SECONDS
  serial=()
  [[ " ${SERIAL_TEST_TARGETS:-} " == *" $target "* ]] && serial=(SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1)
  env ${serial[@]+"${serial[@]}"} swift test --skip-build --filter "^${target}\." ${extra[@]+"${extra[@]}"} &
  runner=$!
  timed_out=0
  while kill -0 "$runner" 2>/dev/null; do
    if (( SECONDS - start >= limit )); then
      timed_out=1
      echo "::error::$target did not finish within ${limit} s; the stacks of its test processes follow"
      # The tests run in children of `swift test` (xctest, swiftpm-testing-helper), which outlive
      # it when only it is killed: every descendant is sampled, then killed.
      processes=()
      queue=("$runner")
      while (( ${#queue[@]} )); do
        parent="${queue[0]}"
        queue=("${queue[@]:1}")
        for child in $(pgrep -P "$parent"); do
          processes+=("$child")
          queue+=("$child")
        done
      done
      for pid in "${processes[@]}"; do
        echo "--- sample of process $pid: $(ps -o command= -p "$pid" | cut -c1-200)"
        sample "$pid" 5 -mayDie 2>&1 || echo "sample could not read process $pid"
      done
      kill -KILL "${processes[@]}" "$runner" 2>/dev/null
      break
    fi
    sleep 2
  done
  wait "$runner"
  status=$?
  (( timed_out )) && status=124
  echo "$target finished with status $status in $((SECONDS - start)) s"
  echo "::endgroup::"
  if [[ $status -ne 0 ]]; then
    failed+=("$target")
  fi
done
if (( ${#failed[@]} )); then
  echo "::error::Failed test targets: ${failed[*]}"
  exit 1
fi

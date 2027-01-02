#!/usr/bin/env bash

set -euo pipefail

host="$(uname -s)"
case "$host" in
  Darwin|Linux) ;;
  *)
    echo "listener smoke is supported only on macOS and Linux" >&2
    exit 2
    ;;
esac

if [[ -z "${TRAIL_HOME:-}" ]]; then
  echo "TRAIL_HOME must isolate the daemon state" >&2
  exit 2
fi

bin_path="${1:-rust/target/debug}"
trail="$bin_path/trail"
traild="$bin_path/traild"
registry="$TRAIL_HOME/runtime/registry-v1.json"

if [[ ! -x "$trail" ]]; then
  echo "Trail CLI executable not found at $trail" >&2
  exit 2
fi
if [[ ! -x "$traild" ]]; then
  echo "Trail daemon executable not found at $traild" >&2
  exit 2
fi

cleanup() {
  if ! "$trail" daemon stop >/dev/null 2>&1; then
    echo "listener smoke cleanup could not confirm daemon shutdown" >&2
  fi
}
trap cleanup EXIT INT TERM

registry_pid() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["pid"])' "$registry"
}

# The daemon's and the client's own lines say where the time of a failed start went. A token is 64
# hexadecimal digits: nothing that long leaves the runner.
print_logs() {
  local log
  for log in "$TRAIL_HOME"/logs/daemon*.log "$TRAIL_HOME"/logs/cli*.log; do
    [[ -f "$log" ]] || continue
    echo "--- ${log##*/}, last 200 lines" >&2
    tail -n 200 "$log" | sed -E 's/[0-9a-f]{64,}/<redacted>/g' >&2
  done
}

start_daemon() {
  if ! "$trail" daemon start; then
    print_logs
    return 1
  fi
}

# A successful stop can also mean the daemon was already gone. Require the
# listener's acknowledgement, then let that instance finish before restarting.
stop_and_wait() {
  local pid="$1" reply
  if ! reply="$("$trail" daemon stop)" || [[ "$reply" != "Trail daemon shutdown was accepted." ]]; then
    echo "daemon shutdown acknowledgement failed for PID $pid" >&2
    return 1
  fi

  for _ in {1..100}; do
    [[ ! -e "$registry" ]] && break
    sleep 0.05
  done

  if [[ -e "$registry" ]]; then
    echo "daemon registry remained after authenticated shutdown" >&2
    return 1
  fi

  for _ in {1..100}; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done

  if kill -0 "$pid" 2>/dev/null; then
    echo "daemon process $pid remained after authenticated shutdown" >&2
    return 1
  fi
}

# macOS checks a newly built executable the first time it runs, which can take seconds for a debug
# build. Running each one here keeps that wait out of the deadline of `daemon start`.
TIMEFORMAT='First run of trail took %R s'
time "$trail" --version
# traild takes no arguments: it refuses one and exits before it touches TRAIL_HOME.
TIMEFORMAT='First run of traild took %R s'
time { refusal="$("$traild" --version 2>&1)" && status=0 || status=$?; }
if [[ "$status" != 1 || "$refusal" != *"traild: daemon_unavailable:"* ]]; then
  echo "traild did not refuse an argument and exit (status $status): $refusal" >&2
  exit 1
fi

TIMEFORMAT='First daemon start took %R s'
time start_daemon
# How much of that the daemon itself spent.
grep -hE 'Daemon (starting|listening)' "$TRAIL_HOME"/logs/daemon*.log | sed -E 's/[0-9a-f]{64,}/<redacted>/g'
"$trail" daemon status | grep -F "Trail daemon is running."

daemon_pid="$(registry_pid)"
token_relative_path="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["tokenRelativePath"])' "$registry")"

devices="$("$trail" devices --json)"
grep -F '"status":"success"' <<<"$devices"
if [[ "$host" == "Linux" ]]; then
  grep -F '"devices":[]' <<<"$devices"
fi

sessions="$("$trail" sessions --json)"
grep -F '"status":"success"' <<<"$sessions"
grep -F '"sessions":[]' <<<"$sessions"

stop_and_wait "$daemon_pid"

"$trail" daemon status | grep -F "Trail daemon is stopped."

if [[ -e "$TRAIL_HOME/runtime/$token_relative_path" ]] \
  || compgen -G "$TRAIL_HOME/runtime/credentials/*.token" >/dev/null; then
  echo "daemon credential remained after shutdown" >&2
  exit 1
fi

# Shutdown is acknowledged over the same listener that it tears down. Repeated cycles protect
# against cancelling the HTTP channel before its `202 Accepted` response has finished writing.
for iteration in {1..12}; do
  echo "Checking listener shutdown cycle $iteration"
  start_daemon >/dev/null
  daemon_pid="$(registry_pid)"
  stop_and_wait "$daemon_pid"
done

trap - EXIT INT TERM

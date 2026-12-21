#!/bin/bash
# Simulator lifecycle for the "iOS Simulator integration" workflow.
#
#   ci-ios-simulator.sh preflight       fail fast when CoreSimulator does not answer
#   ci-ios-simulator.sh create          create and boot a Simulator named for this run; prints its UDID
#   ci-ios-simulator.sh cleanup [UDID]  delete the run's Simulator and any left by earlier runs
#
# CoreSimulator can stop answering, so every simctl call here is bounded.
# Only Simulators whose name starts with the prefix below are ever created or deleted.
set -euo pipefail

prefix="trail-ci-ios"
run_name="${prefix}-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
step_seconds="${SIMCTL_TIMEOUT_SECONDS:-60}"
change_seconds="${SIMCTL_CHANGE_TIMEOUT_SECONDS:-180}"
boot_seconds="${SIMCTL_BOOT_TIMEOUT_SECONDS:-300}"

# Runs a command with a deadline, whatever tools the runner has.
bounded() {
    local seconds="$1"
    shift
    perl -e 'alarm shift; exec @ARGV or die "exec failed: $!\n"' "$seconds" "$@"
}

simctl() { bounded "$step_seconds" xcrun simctl "$@"; }
# create, shutdown and delete can legitimately take longer than a listing.
simctl_change() { bounded "$change_seconds" xcrun simctl "$@"; }

restart_core_simulator() {
    echo "Restarting CoreSimulatorService" >&2
    killall -9 com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null || true
    sleep 5
}

# 0 answers, 142 (SIGALRM) hung, anything else is an ordinary simctl failure.
probe() {
    local status=0
    simctl list devices >/dev/null 2>&1 || status=$?
    return "$status"
}

preflight() {
    local status=0
    probe || status=$?
    if [ "$status" -eq 0 ]; then
        echo "CoreSimulator answers"
        return 0
    fi
    if [ "$status" -ne 142 ]; then
        echo "simctl list devices failed with status $status; not a hang, so CoreSimulator is left running" >&2
        return 1
    fi
    echo "simctl list devices did not answer within ${step_seconds}s" >&2
    restart_core_simulator
    if probe; then
        echo "CoreSimulator answers after a restart"
        return 0
    fi
    echo "CoreSimulator is still unresponsive after a restart; the runner needs attention" >&2
    return 1
}

create() {
    local runtime device_type udid runtimes choice
    runtimes="$(simctl list runtimes -j)" || { echo "simctl list runtimes failed or timed out" >&2; return 1; }
    choice="$(python3 -c '
import json, sys
for runtime in json.load(sys.stdin)["runtimes"]:
    if "SimRuntime.iOS-27-" not in runtime["identifier"] or not runtime.get("isAvailable"):
        continue
    for device_type in runtime["supportedDeviceTypes"]:
        if device_type["name"].startswith("iPhone"):
            print(runtime["identifier"], device_type["identifier"])
            raise SystemExit
raise SystemExit("No available iPhone device type on an iOS 27 runtime")
' <<<"$runtimes")" || return 1
    read -r runtime device_type <<<"$choice"
    udid="$(simctl_change create "$run_name" "$device_type" "$runtime")"
    # Print before booting so the caller can clean up even when the boot fails.
    echo "$udid"
    echo "udid=$udid" >> "${GITHUB_OUTPUT:-/dev/null}"
    bounded "$change_seconds" xcrun simctl boot "$udid" >&2
    bounded "$boot_seconds" xcrun simctl bootstatus "$udid" -b >&2
}

cleanup() {
    local failed=0 udid listing
    local udids=()
    if [ -n "${1:-}" ]; then
        udids+=("$1")
    fi
    # Left behind by earlier runs of this workflow (cancelled or timed out before cleanup).
    listing="$(simctl list devices -j)" || { echo "simctl list devices failed or timed out; nothing deleted" >&2; return 1; }
    if [ -z "$listing" ]; then
        echo "simctl list devices printed nothing; nothing deleted" >&2
        return 1
    fi
    while IFS= read -r udid; do
        if [ -n "$udid" ]; then
            udids+=("$udid")
        fi
    done < <(PREFIX="$prefix" python3 -c '
import json, os, sys
prefix = os.environ["PREFIX"] + "-"
for devices in json.load(sys.stdin)["devices"].values():
    for device in devices:
        if device["name"].startswith(prefix):
            print(device["udid"])
' <<<"$listing")
    if [ "${#udids[@]}" -eq 0 ]; then
        echo "No CI Simulators to delete"
        return 0
    fi
    for udid in $(printf '%s\n' "${udids[@]}" | sort -u); do
        echo "Deleting Simulator $udid"
        # Already shut down is not an error here; delete is the proof.
        simctl_change shutdown "$udid" >&2 || true
        if ! simctl_change delete "$udid"; then
            echo "Could not delete Simulator $udid" >&2
            failed=1
        fi
    done
    return "$failed"
}

case "${1:-}" in
    preflight) preflight ;;
    create) create ;;
    cleanup) shift; cleanup "$@" ;;
    *) echo "usage: $0 preflight|create|cleanup [UDID]" >&2; exit 2 ;;
esac

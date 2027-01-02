"""Exercise the listener smoke against a CLI with asynchronous shutdown."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SMOKE = Path(__file__).with_name("ci-listener-smoke.sh")
CLI = r"""
set -eu
cd "$TRAIL_HOME"
registry=runtime/registry-v1.json
echo "trail $*" >> calls
case "$1 ${2:-}" in
  "--version ") echo "trail 0.0.0" ;;
  "daemon start")
    if [[ "$MODE" == broken ]]; then
      mkdir -p logs
      printf 'Daemon starting\ntoken=%s\n' "$TOKEN" > logs/daemon.dev.log
      echo "error [timeout]: The daemon lifecycle deadline expired." >&2
      exit 1
    fi
    mkdir -p logs
    printf 'Daemon starting\nDaemon listening\n' > logs/daemon.dev.log
    if [[ -e "$registry" ]]; then
      echo "start during shutdown" >&2
      exit 1
    fi
    echo start >> starts
    pid=$$
    # The parent script stays alive throughout the bounded process check.
    if [[ "$MODE" == lingering && -e first ]]; then
      pid=$PPID
    fi
    printf '{"pid":%d,"tokenRelativePath":"token"}' "$pid" > "$registry" ;;
  "daemon status")
    if [[ -e "$registry" ]]; then
      echo "Trail daemon is running."
    else
      echo "Trail daemon is stopped."
    fi ;;
  "devices --json") echo '{"status":"success","devices":[]}' ;;
  "sessions --json") echo '{"status":"success","sessions":[]}' ;;
  "daemon stop")
    if [[ ! -e "$registry" ]]; then
      echo "Trail daemon is already stopped."
    elif [[ ! -e first ]]; then
      mv "$registry" first
      echo "Trail daemon shutdown was accepted."
    elif [[ "$MODE" == delayed ]]; then
      touch pending
      echo "Trail daemon shutdown was accepted."
    elif [[ "$MODE" == lingering ]]; then
      mv "$registry" stopped
      echo "Trail daemon shutdown was accepted."
    else
      mv "$registry" stopped
      echo "Trail daemon is already stopped."
    fi ;;
  *) exit 2 ;;
esac
"""

DAEMON = r"""
set -eu
echo "traild $*" >> "$TRAIL_HOME/calls"
if [[ "$MODE" == deaf ]]; then
  exit 0
fi
echo "traild: daemon_unavailable: The Trail daemon could not start or shut down cleanly." >&2
exit 1
"""

SIXTY_FOUR_HEX = "ab" * 32

# Advance shutdown only when the smoke checks for completion. No wall-clock delay.
WAIT = """
set -eu
cd "$TRAIL_HOME"
if [[ -e pending ]]; then
    mv runtime/registry-v1.json stopped
    mv pending completed
    echo wait >> waits
fi
"""


class ListenerSmokeTests(unittest.TestCase):
    def run_smoke(self, mode):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            (home / "runtime").mkdir()
            tools = home / "test tools"
            tools.mkdir()
            for name, body in (("trail", CLI), ("traild", DAEMON), ("sleep", WAIT)):
                executable = tools / name
                executable.write_text("#!/bin/bash\n" + body)
                executable.chmod(0o755)
            env = dict(os.environ, TRAIL_HOME=directory, MODE=mode, TOKEN=SIXTY_FOUR_HEX,
                       PATH=str(tools) + os.pathsep + os.environ["PATH"])
            result = subprocess.run(["bash", str(SMOKE), str(tools)], env=env, capture_output=True,
                                    text=True, timeout=20)

            def lines(name):
                return (home / name).read_text().splitlines() if (home / name).exists() else []

            self.calls = lines("calls")
            return result, len(lines("starts")), len(lines("waits"))

    def test_every_restart_waits_for_shutdown_including_the_last_cycle(self):
        result, starts, waits = self.run_smoke("delayed")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((starts, waits), (13, 12))

    def test_already_stopped_is_not_a_shutdown_acknowledgement(self):
        result, starts, _ = self.run_smoke("stopped")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("acknowledgement failed", result.stderr)
        self.assertEqual(starts, 2)

    def test_registry_removal_alone_does_not_prove_process_exit(self):
        result, starts, _ = self.run_smoke("lingering")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("remained after authenticated shutdown", result.stderr)
        self.assertEqual(starts, 2)

    def test_each_executable_runs_once_before_the_first_daemon_start(self):
        result, _, _ = self.run_smoke("delayed")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls[:3], ["trail --version", "traild --version", "trail daemon start"])
        self.assertIn("Daemon listening", result.stdout)

    def test_a_daemon_that_does_not_refuse_the_argument_fails_the_smoke(self):
        result, starts, _ = self.run_smoke("deaf")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("traild did not refuse an argument", result.stderr)
        self.assertEqual(starts, 0)

    def test_a_failed_start_prints_the_daemon_log_without_the_token(self):
        result, _, _ = self.run_smoke("broken")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Daemon starting", result.stderr)
        self.assertIn("token=<redacted>", result.stderr)
        self.assertNotIn(SIXTY_FOUR_HEX, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()

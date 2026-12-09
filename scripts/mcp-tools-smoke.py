#!/usr/bin/env python3
"""Read-only TrailMCP -> TrailClient -> traild subprocess smoke."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from typing import Any


MCP_PROFILE = "all"


class SmokeFailure(RuntimeError):
    pass


class MCPProcess:
    def __init__(self, trail: Path, environment: dict[str, str]) -> None:
        self.process = subprocess.Popen(
            [str(trail), "mcp", "--toolset", MCP_PROFILE],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            env=environment,
        )
        self.stdout_lines: list[str] = []
        self.next_request_id = 1

    def notify(self, method: str, params: dict[str, Any]) -> None:
        self._write({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        request_id = self.next_request_id
        self.next_request_id += 1
        self._write(
            {
                "jsonrpc": "2.0",
                "id": request_id,
                "method": method,
                "params": params,
            }
        )
        response = self._read_json_line()
        if response.get("jsonrpc") != "2.0" or response.get("id") != request_id:
            raise SmokeFailure(f"unexpected JSON-RPC response: {response!r}")
        if "error" in response:
            raise SmokeFailure(f"MCP protocol error: {response['error']!r}")
        return response

    def call_tool(self, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
        response = self.request(
            "tools/call",
            {"name": name, "arguments": arguments},
        )
        result = response.get("result")
        if not isinstance(result, dict):
            raise SmokeFailure(f"{name} returned no MCP result")
        if result.get("isError") is True:
            raise SmokeFailure(f"{name} failed: {result!r}")
        structured = result.get("structuredContent")
        if not isinstance(structured, dict):
            raise SmokeFailure(f"{name} returned no structuredContent")
        return structured

    def close(self) -> str:
        if self.process.stdin is None:
            raise SmokeFailure("MCP stdin was unavailable")
        self.process.stdin.close()
        self.process.stdin = None
        try:
            status = self.process.wait(timeout=10)
        except subprocess.TimeoutExpired as error:
            self.process.kill()
            self.process.wait(timeout=2)
            raise SmokeFailure("trail mcp did not exit after EOF") from error

        if self.process.stdout is None or self.process.stderr is None:
            raise SmokeFailure("MCP output pipes were unavailable")
        remainder = self.process.stdout.read()
        stderr = self.process.stderr.read()
        for line in remainder.splitlines():
            if line:
                self.stdout_lines.append(line)
                self._decode_json_rpc(line)
        if status != 0:
            raise SmokeFailure(f"trail mcp exited {status}; stderr={stderr!r}")
        return stderr

    def terminate_if_needed(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)

    def _write(self, payload: dict[str, Any]) -> None:
        if self.process.stdin is None:
            raise SmokeFailure("MCP stdin was unavailable")
        self.process.stdin.write(json.dumps(payload, sort_keys=True) + "\n")
        self.process.stdin.flush()

    def _read_json_line(self) -> dict[str, Any]:
        if self.process.stdout is None:
            raise SmokeFailure("MCP stdout was unavailable")
        line = self.process.stdout.readline()
        if not line:
            stderr = self.process.stderr.read() if self.process.stderr else ""
            raise SmokeFailure(f"trail mcp closed stdout early; stderr={stderr!r}")
        line = line.rstrip("\n")
        self.stdout_lines.append(line)
        return self._decode_json_rpc(line)

    @staticmethod
    def _decode_json_rpc(line: str) -> dict[str, Any]:
        try:
            value = json.loads(line)
        except json.JSONDecodeError as error:
            raise SmokeFailure(f"non-JSON content reached MCP stdout: {line!r}") from error
        if not isinstance(value, dict) or value.get("jsonrpc") != "2.0":
            raise SmokeFailure(f"non-JSON-RPC content reached MCP stdout: {line!r}")
        return value


def resolve_trail(explicit: str | None, next_root: Path) -> Path:
    if explicit:
        trail = Path(explicit).resolve()
    else:
        result = subprocess.run(
            [
                "swift",
                "build",
                "--package-path",
                str(next_root),
                "--show-bin-path",
            ],
            check=True,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        trail = Path(result.stdout.strip()) / "trail"
    if not trail.is_file() or not os.access(trail, os.X_OK):
        raise SmokeFailure(f"Trail executable is unavailable: {trail}")
    return trail


def run_command(
    trail: Path,
    arguments: list[str],
    environment: dict[str, str],
    *,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(trail), *arguments],
        env=environment,
        check=check,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=20,
    )


def expected_tool_names(trail: Path, environment: dict[str, str]) -> list[str]:
    result = run_command(
        trail,
        ["mcp", "catalog", "--toolset", MCP_PROFILE, "--json"],
        environment,
    )
    try:
        envelope = json.loads(result.stdout)
        names = [tool["name"] for tool in envelope["data"]["tools"]]
    except (ValueError, KeyError, TypeError) as error:
        raise SmokeFailure(f"mcp catalog returned an unreadable envelope: {error!r}") from error
    if envelope.get("command") != "mcp.catalog" or envelope.get("status") != "success" or not names:
        raise SmokeFailure(f"mcp catalog did not succeed: {result.stdout[:200]!r}")
    return names


def wait_for_registry_removal(home: Path, timeout_seconds: float = 15) -> None:
    registry = home / "runtime" / "registry-v1.json"
    deadline = time.monotonic() + timeout_seconds
    while registry.exists() and time.monotonic() < deadline:
        time.sleep(0.05)
    if registry.exists():
        raise SmokeFailure(f"daemon registry remained after shutdown: {registry}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--trail", help="Path to an already-built Trail executable")
    arguments = parser.parse_args()

    home_text = os.environ.get("TRAIL_HOME")
    if not home_text:
        raise SmokeFailure("TRAIL_HOME must point to an isolated smoke directory")
    home = Path(home_text).resolve()
    home.mkdir(parents=True, exist_ok=True)

    next_root = Path(__file__).resolve().parents[1]
    trail = resolve_trail(arguments.trail, next_root)
    environment = dict(os.environ)
    environment["TRAIL_HOME"] = str(home)

    mcp: MCPProcess | None = None
    capability_device: str | None = None
    stderr = ""
    try:
        expected_tools = expected_tool_names(trail, environment)
        run_command(trail, ["daemon", "start"], environment)
        mcp = MCPProcess(trail, environment)

        initialized = mcp.request(
            "initialize",
            {
                "protocolVersion": "2025-11-25",
                "capabilities": {},
                "clientInfo": {"name": "trail-mcp-tools-smoke", "version": "1"},
            },
        )
        if initialized.get("result", {}).get("serverInfo", {}).get("name") != "trail":
            raise SmokeFailure("initialize did not identify the Trail MCP server")
        mcp.notify("notifications/initialized", {})

        listed = mcp.request("tools/list", {})
        tools = listed.get("result", {}).get("tools")
        names = [tool.get("name") for tool in tools] if isinstance(tools, list) else None
        if names is None:
            raise SmokeFailure("tools/list returned no tool array")
        missing = sorted(set(expected_tools) - set(names))
        extra = sorted(set(names) - set(expected_tools))
        if missing or extra or len(names) != len(set(names)):
            raise SmokeFailure(
                f"MCP catalog differs from `mcp catalog`: missing={missing!r} extra={extra!r}"
            )

        devices_result = mcp.call_tool("list_devices", {})
        sessions_result = mcp.call_tool("list_sessions", {})
        if not isinstance(devices_result.get("devices"), list):
            raise SmokeFailure("list_devices returned an invalid device list")
        if not isinstance(sessions_result.get("sessions"), list):
            raise SmokeFailure("list_sessions returned an invalid session list")

        for device in devices_result["devices"]:
            if isinstance(device, dict) and device.get("observedState") == "started":
                candidate = device.get("deviceId")
                if isinstance(candidate, str) and candidate:
                    capability_device = candidate
                    break

        if capability_device is not None:
            capabilities = mcp.call_tool(
                "list_capabilities",
                {"deviceId": capability_device},
            )
            if capabilities.get("deviceId") != capability_device:
                raise SmokeFailure("capability discovery returned a different device")

            after = mcp.call_tool("list_sessions", {})
            for session in after.get("sessions", []):
                if not isinstance(session, dict):
                    raise SmokeFailure("list_sessions returned a malformed session")
                if session.get("owners") or session.get("claims") or session.get("refcount") != 0:
                    raise SmokeFailure(f"MCP tool call leaked session ownership: {session!r}")

        stderr = mcp.close()
        print(
            json.dumps(
                {
                    "status": "success",
                    "toolCount": len(expected_tools),
                    "deviceCount": len(devices_result["devices"]),
                    "capabilityDevice": capability_device,
                    "mcpStdoutFrames": len(mcp.stdout_lines),
                    "mcpStderrBytes": len(stderr.encode("utf-8")),
                },
                sort_keys=True,
            )
        )
        return 0
    finally:
        if mcp is not None:
            mcp.terminate_if_needed()
        stopped = run_command(trail, ["daemon", "stop"], environment, check=False)
        if stopped.returncode not in (0, 1):
            print(stopped.stderr, file=sys.stderr)
        wait_for_registry_removal(home)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (SmokeFailure, subprocess.SubprocessError, OSError) as error:
        print(f"mcp-tools-smoke failed: {error}", file=sys.stderr)
        raise SystemExit(1)

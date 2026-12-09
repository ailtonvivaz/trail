#!/usr/bin/env python3
"""Talk to `trail mcp` over stdio and measure what an agent would receive.

  mcp_probe.py list  <trail-binary> <profile> <out-dir>
      tools/list for one profile: saves the raw JSON and a per-tool token table.
  mcp_probe.py call  <trail-binary> <profile> <out-dir> <label> <tool> '<json arguments>'
      one tools/call: saves the raw result and prints its size by channel.
  mcp_probe.py flow  <trail-binary> <profile> <out-dir> <steps.json> [device]
      several calls on ONE server process (steps: [{"label","tool","arguments"}]);
      "$DEVICE" in the steps becomes [device] (the flows in flows/ use it).

Token counts come from count_tokens.count (tiktoken o200k_base, a proxy; see that file).
Image payloads are counted in bytes, never as text tokens.
"""
import json
import os
import subprocess
import sys
import time

from count_tokens import count


class Server:
    def __init__(self, binary: str, profile: str) -> None:
        arguments = [binary, "mcp"]
        for name in profile.split(","):
            arguments += ["--toolset", name]
        self.process = subprocess.Popen(
            arguments,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=os.environ.copy(),
        )
        self.next_id = 0
        self.initialize = self.request(
            "initialize",
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "claude-code", "version": "probe"},
            },
        )
        self.notify("notifications/initialized", {})

    def notify(self, method: str, params: dict) -> None:
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method: str, params: dict) -> dict:
        self.next_id += 1
        self._send({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        while True:
            line = self.process.stdout.readline()
            if not line:
                raise RuntimeError("the server closed its output")
            message = json.loads(line)
            if message.get("id") == self.next_id and ("result" in message or "error" in message):
                return message

    def _send(self, message: dict) -> None:
        self.process.stdin.write((json.dumps(message) + "\n").encode())
        self.process.stdin.flush()

    def close(self) -> None:
        self.process.stdin.close()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.terminate()


def compact(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def list_tools(binary: str, profile: str, out_dir: str) -> None:
    server = Server(binary, profile)
    tools = []
    cursor = None
    while True:
        reply = server.request("tools/list", {"cursor": cursor} if cursor else {})
        tools += reply["result"]["tools"]
        cursor = reply["result"].get("nextCursor")
        if not cursor:
            break
    instructions = server.initialize["result"].get("instructions", "")
    server.close()

    os.makedirs(out_dir, exist_ok=True)
    with open(os.path.join(out_dir, f"tools-{profile}.json"), "w") as handle:
        json.dump(tools, handle, ensure_ascii=False, indent=1)

    rows = []
    for tool in tools:
        parts = {
            "name+title": count(tool["name"] + " " + tool.get("title", "")),
            "description": count(tool.get("description", "")),
            "input": count(compact(tool.get("inputSchema", {}))),
            "output": count(compact(tool["outputSchema"])) if "outputSchema" in tool else 0,
            "annotations+meta": count(
                compact({k: tool[k] for k in ("annotations", "_meta") if k in tool})
            ),
            "total": count(compact(tool)),
        }
        always = bool(tool.get("_meta", {}).get("anthropic/alwaysLoad"))
        rows.append((tool["name"], parts, always, len(compact(tool).encode())))

    keys = ["name+title", "description", "input", "output", "annotations+meta", "total"]
    lines = ["tool\t" + "\t".join(keys) + "\tbytes\talwaysLoad"]
    for name, parts, always, size in sorted(rows, key=lambda row: -row[1]["total"]):
        lines.append(
            name + "\t" + "\t".join(str(parts[key]) for key in keys) + f"\t{size}\t{int(always)}"
        )
    totals = {key: sum(parts[key] for _, parts, _, _ in rows) for key in keys}
    lines.append("TOTAL\t" + "\t".join(str(totals[key]) for key in keys))
    lines.append(f"tools\t{len(rows)}")
    lines.append(f"alwaysLoad\t{sum(1 for row in rows if row[2])}")
    lines.append(f"instructions\t{count(instructions)}")
    table = "\n".join(lines) + "\n"
    with open(os.path.join(out_dir, f"tools-{profile}.tsv"), "w") as handle:
        handle.write(table)
    print(table)


def measure(result: dict) -> dict:
    text_tokens = 0
    image_bytes = 0
    for block in result.get("content", []):
        if block.get("type") == "text":
            text_tokens += count(block.get("text", ""))
        elif block.get("type") == "image":
            image_bytes += len(block.get("data", "")) * 3 // 4
    structured = result.get("structuredContent")
    return {
        "isError": bool(result.get("isError")),
        "textTokens": text_tokens,
        "structuredTokens": count(compact(structured)) if structured is not None else 0,
        "structuredBytes": len(compact(structured).encode()) if structured is not None else 0,
        "imageBytes": image_bytes,
    }


def strip_images(result: dict) -> dict:
    cleaned = dict(result)
    cleaned["content"] = [
        {**block, "data": f"<{len(block.get('data', ''))} base64 chars>"}
        if block.get("type") == "image"
        else block
        for block in result.get("content", [])
    ]
    return cleaned


def run_steps(binary: str, profile: str, out_dir: str, steps: list) -> None:
    os.makedirs(out_dir, exist_ok=True)
    server = Server(binary, profile)
    try:
        for step in steps:
            # A cold Runner answers `retryable` once or twice; an agent would retry too.
            for attempt in range(4):
                reply = server.request(
                    "tools/call", {"name": step["tool"], "arguments": step.get("arguments", {})}
                )
                result = reply.get("result") or {"isError": True, "content": [
                    {"type": "text", "text": compact(reply.get("error"))}]}
                text = result["content"][0].get("text", "") if result.get("content") else ""
                if not (result.get("isError") and '"retryable":true' in text) or attempt == 3:
                    break
                with open(os.path.join(out_dir, f"{step['label']}.retry{attempt}.json"), "w") as handle:
                    json.dump(result, handle, ensure_ascii=False, indent=1)
                print(f"  retry {step['label']}: {text[:160]}")
                time.sleep(6)
            sizes = measure(result)
            with open(os.path.join(out_dir, f"{step['label']}.json"), "w") as handle:
                json.dump(strip_images(result), handle, ensure_ascii=False, indent=1)
            print(f"{step['label']}\t{step['tool']}\t" + compact(sizes))
            if sizes["isError"]:
                print("  " + result["content"][0].get("text", "")[:600])
    finally:
        server.close()


def main() -> None:
    mode, binary, profile, out_dir = sys.argv[1:5]
    if mode == "list":
        list_tools(binary, profile, out_dir)
    elif mode == "call":
        label, tool, arguments = sys.argv[5:8]
        run_steps(binary, profile, out_dir, [
            {"label": label, "tool": tool, "arguments": json.loads(arguments)}])
    elif mode == "flow":
        with open(sys.argv[5]) as handle:
            steps = json.load(handle)
        if len(sys.argv) > 6:
            steps = json.loads(json.dumps(steps).replace("$DEVICE", sys.argv[6]))
        run_steps(binary, profile, out_dir, steps)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()

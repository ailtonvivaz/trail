#!/usr/bin/env python3
"""A stdio MCP server that replays a saved tools/list, to measure what a client puts in context.

  fake_mcp.py TOOLS.json [--strip-output-schema] [--strip-always-load] [--no-instructions]

It never runs a tool: tools/call answers a fixed text. Use with
`claude -p --mcp-config ... --strict-mcp-config --output-format json` and compare usage.
"""
import json
import sys

tools = json.load(open(sys.argv[1]))
flags = set(sys.argv[2:])
if "--strip-output-schema" in flags:
    for tool in tools:
        tool.pop("outputSchema", None)
if "--strip-always-load" in flags:
    for tool in tools:
        tool.pop("_meta", None)
instructions = "" if "--no-instructions" in flags else "Replay server for measurement."

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    message = json.loads(line)
    if "id" not in message:
        continue
    method = message.get("method")
    if method == "initialize":
        result = {
            "protocolVersion": message["params"].get("protocolVersion", "2025-06-18"),
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": "trail", "version": "replay"},
            "instructions": instructions,
        }
    elif method == "tools/list":
        result = {"tools": tools}
    elif method == "tools/call":
        result = {"content": [{"type": "text", "text": "replay"}]}
    else:
        result = {}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}) + "\n")
    sys.stdout.flush()

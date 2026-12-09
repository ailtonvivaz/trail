# Agent surface yardstick

Measures what an agent receives from Trail: the MCP catalog, the responses of a flow, and the
evaluation task. Results go to the feature's measurements folder. Raw output goes to
`out/` (ignored).

## Setup (once)

```sh
cd scripts/agent-surface
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
```

Token counts are tiktoken `o200k_base`, a proxy for Claude's tokenizer (Claude runs ~10–30% higher on
JSON). Use them to compare, not as Claude's bill. For Claude's own count, `fake_mcp.py` + `claude -p`.

## Scripts

| Script | What it does |
|---|---|
| `mcp_probe.py list <trail> <profile> <out>` | `tools/list` of a profile: raw JSON + per-tool token table (`tools-<profile>.tsv`) |
| `mcp_probe.py flow <trail> <profile> <out> flows/flow-ios.json <device>` | runs a flow on one MCP server; one JSON per step + sizes by channel |
| `mcp_probe.py call <trail> <profile> <out> <label> <tool> '<json>'` | one call |
| `breakdown.py <out>/<step>.json [depth]` | tokens of one result by JSON key |
| `count_tokens.py FILE... \| -` | tokens and bytes of files or stdin |
| `fake_mcp.py tools.json [--strip-output-schema] [--strip-always-load] [--no-instructions]` | replays a saved `tools/list` so `claude -p` usage shows what a client loads |
| `eval_task.py --trail <abs trail> --device D --platform ios\|android --model haiku --expect <version> [--surface mcp\|cli] [--runs 5] [--out f.tsv] [--reset-cmd C] [--dry-run]` | `claude -p` drives the device through Trail (MCP strict, or CLI + skill) on `tasks/*.json`; one TSV row per run, raw JSON in `<out>-raw/` |

`trail mcp catalog --toolset basic [--json]` gives the catalog in bytes with no daemon and no Python.

## Rules

- Use an isolated daemon: `export TRAIL_HOME=$(mktemp -d)`; stop it at the end.
- Flows need a device slot (one lane at a time); boot and shut the device down through Trail.
- Example: `.venv/bin/python mcp_probe.py list ../../.build/out/Products/Debug/trail basic out/catalog` reproduces
  `measurements/tools-drive.tsv` (history; the new run is `tools-basic.tsv`).

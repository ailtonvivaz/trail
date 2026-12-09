# scripts/verification/perf

Raw Trail benchmark results. The measured JSON files live here; the human-readable summary sits next to them, in `.md`.

## Arquivos

- `perf-result.schema.json`: schema (draft 2020-12) of a result file. Warm (`warm`) and
  cold (`cold`) are separate groups and are never averaged together. Samples in ms, with a summary
  (p50/p95/p99 nearest-rank, min, max, MAD, n).
- `<suite>/<suite>.<YYYYMMDDTHHMMSSZ>.json`: one result per run, for example
  `cli-e2e/cli-e2e.20261119T120000Z.json`. **Never overwritten**: the scripts open with exclusive
  creation and refuse if the file exists.

## How to run

Python 3 only (stdlib). None of these scripts builds, or opens a simulator or emulator.

```bash
# tests of the pure parts
python3 -m unittest scripts/test_bench_ab.py scripts/test_benchmark_cli_e2e.py -v

# paired A/B (A = baseline, B = candidate; each command prints {"metrics": {...}})
python3 scripts/bench-ab.py --suite cli-e2e --metric cli_sessions_ms --pairs 5 \
  --a "python3 scripts/benchmark-cli-e2e.py --trail /A/trail --home /tmp/home-a --probe sessions --metrics-only" \
  --b "python3 scripts/benchmark-cli-e2e.py --trail /B/trail --home /tmp/home-b --probe sessions --metrics-only"

# A/A calibration (same command on both sides, 10 rounds): must exit 0
python3 scripts/bench-ab.py --aa "<command>" --rounds 10 --metric <metric>

# CLI and MCP against a real daemon (isolated home, no device)
python3 scripts/benchmark-cli-e2e.py --trail <trail binary> --home <isolated TRAIL_HOME>
```

Input contract of `bench-ab.py`: each side prints a JSON object
`{"metrics": {"<name>": {"unit": "ms", "samples": [..]}}}` (non-empty list of finite numbers).
With more than one metric use `--metric`. A pair is one round (A once, B once, order
A,B / B,A alternating); a side's value in the pair is the median of that run's samples.

## Decision rule

With Δ = median(B) − median(A) over the valid pairs, raw MAD of side A, thresholds
`|Δ| > 2 × MAD` and `|Δ| ≥ 3 %` of A's median:

| Situation | Verdict | Exit |
|---|---|---|
| B loses in every pair and passes both thresholds | `regression` | `1` |
| B wins in every pair and passes both thresholds | `improved` | `0` |
| mixed pairs, or \|Δ\| below either threshold | `no_difference` | `0` |
| host guard failed, fewer than 5 valid pairs, or one side's MAD > 10 % of its median | `inconclusive` | `2` |

Only `improved` allows recording a gain. Quiet-host guard: 1-minute load average
< 4 (`--max-load`) and no build, Simulator or emulator process above 5 % of one core
(`ps -A -o %cpu=,comm=`). `--no-host-guard` skips the guard and the result records `outcome: skipped`.
Before they count, the thresholds go through A/A (10 rounds of 5 pairs; all must give `no_difference`).

#!/usr/bin/env python3
"""Evaluation task: an agent (`claude -p`) drives a device through Trail and answers a question.

  eval_task.py --trail <abs trail> --device <name|id> --platform ios|android --model haiku \
      --expect <version> [--surface mcp|cli] [--runs 5] [--out results.tsv] [--dry-run]

Surfaces:
  mcp  strict MCP config with only the Trail server; only mcp__trail__* tools are available.
  cli  no MCP; only Bash(trail:*); the trail binary's dir is first on PATH and the output of
       `trail guide` (the skill text) is passed with --append-system-prompt.
The agent is NOT told how Trail works: discovering it is what is measured.
The daemon is isolated through TRAIL_HOME (default: a fresh temp dir).
--reset-cmd is a shell command run before each run (for example a `trail app launch --relaunch`-style
command to leave Settings at its root; check the real syntax with `trail app --help`).
Output: one TSV row per run, raw `claude` JSON in <out-stem>-raw/.
"""
import argparse
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
COLUMNS = ["date", "task", "platform", "surface", "model", "run", "success", "turns", "input_tokens",
           "cache_creation", "cache_read", "output_tokens", "cost_usd", "duration_s", "answer"]
DISALLOWED = "Bash,Edit,Write,Read,Glob,Grep,WebFetch,WebSearch,Task,NotebookEdit,TodoWrite"


def fail(message):
    print(f"eval_task: {message}", file=sys.stderr)
    sys.exit(2)


def norm(text):
    return " ".join(str(text).split()).lower()


def build_command(args, prompt, mcp_config_path, guide):
    command = ["claude", "-p", prompt, "--model", args.model, "--output-format", "json",
               "--max-turns", str(args.max_turns), "--strict-mcp-config", "--mcp-config", mcp_config_path,
               # The user's skills (a `trail` skill among them) stay out: the agent only learns Trail
               # from the surface being measured. User CLAUDE.md and hooks still load (--safe-mode and
               # --bare drop the MCP server or OAuth), so before and after must run on one config.
               "--disable-slash-commands", "--no-session-persistence"]
    if args.surface == "mcp":
        command += ["--tools", "", "--allowedTools", "mcp__trail__*"]
    else:
        command += ["--tools", "Bash", "--allowedTools", "Bash(trail:*)",
                    "--disallowedTools", DISALLOWED.replace("Bash,", ""),
                    "--append-system-prompt", guide]
    return command


def run_environment(args, home):
    env = os.environ.copy()
    env["TRAIL_HOME"] = home
    if args.surface == "cli":
        env["PATH"] = os.path.dirname(args.trail) + os.pathsep + env.get("PATH", "")
    return env


def trail_guide(args, env):
    help_text = subprocess.run([args.trail, "--help"], capture_output=True, text=True, env=env, timeout=60)
    if "guide" not in help_text.stdout + help_text.stderr:
        fail(f"`{args.trail} --help` does not list a `guide` command; the CLI surface needs the skill text")
    guide = subprocess.run([args.trail, "guide"], capture_output=True, text=True, env=env, timeout=60)
    if guide.returncode != 0 or not guide.stdout.strip():
        fail(f"`{args.trail} guide` failed ({guide.returncode}): {guide.stderr.strip()}")
    return guide.stdout


def run_once(args, command, env, cwd):
    """Returns (parsed result dict or None, raw text, answer-on-failure)."""
    try:
        done = subprocess.run(command, capture_output=True, text=True, env=env, cwd=cwd, timeout=args.timeout)
    except subprocess.TimeoutExpired:
        print(f"eval_task: claude timed out after {args.timeout}s", file=sys.stderr)
        return None, "", "timeout"
    if done.stderr.strip():
        print(f"eval_task: claude stderr: {done.stderr.strip()[:500]}", file=sys.stderr)
    try:
        return json.loads(done.stdout), done.stdout, ""
    except json.JSONDecodeError as error:
        print(f"eval_task: unparsable claude output (exit {done.returncode}): {error}", file=sys.stderr)
        return None, done.stdout, "unparsable output"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--trail", required=True)
    p.add_argument("--device", required=True)
    p.add_argument("--platform", required=True, choices=["ios", "android"])
    p.add_argument("--model", required=True)
    p.add_argument("--expect", required=True)
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--surface", choices=["mcp", "cli"], default="mcp")
    p.add_argument("--task")
    p.add_argument("--out", default="eval-results.tsv")
    p.add_argument("--home")
    p.add_argument("--max-turns", type=int, default=40)
    p.add_argument("--timeout", type=int, default=600)
    p.add_argument("--reset-cmd")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()

    args.trail = os.path.abspath(args.trail)
    task_path = args.task or os.path.join(HERE, "tasks", f"settings-about-{args.platform}.json")
    with open(task_path) as handle:
        task = json.load(handle)
    prompt = task["prompt"].format(device=args.device, expect=args.expect)
    needle = task["check"]["contains"].format(device=args.device, expect=args.expect)

    home = args.home or tempfile.mkdtemp(prefix="trail-eval-home-")
    env = run_environment(args, home)
    work = tempfile.mkdtemp(prefix="trail-eval-cwd-")
    if args.surface == "mcp":
        mcp_config = {"mcpServers": {"trail": {"command": args.trail, "args": ["mcp"],
                                               "env": {"TRAIL_HOME": home}}}}
    else:
        mcp_config = {"mcpServers": {}}
    config_path = os.path.join(work + "-config.json")
    guide = "<trail guide output>" if args.dry_run else (trail_guide(args, env) if args.surface == "cli" else "")
    command = build_command(args, prompt, config_path, guide)

    if args.dry_run:
        print("command:", " ".join(shlex.quote(c) for c in command))
        print("cwd: <fresh empty temp dir>")
        print("env: TRAIL_HOME=" + shlex.quote(home) +
              (" PATH=" + shlex.quote(os.path.dirname(args.trail)) + ":$PATH" if args.surface == "cli" else ""))
        print("mcp config:", json.dumps(mcp_config, indent=2))
        print(f"check: success = not is_error and {needle!r} in answer (whitespace-normalized, case-insensitive)")
        return 0

    with open(config_path, "w") as handle:
        json.dump(mcp_config, handle)
    stem = os.path.splitext(args.out)[0]
    raw_dir = stem + "-raw"
    os.makedirs(raw_dir, exist_ok=True)
    new_file = not os.path.exists(args.out)
    stats = defaultdict(list)
    with open(args.out, "a") as out:
        if new_file:
            out.write("\t".join(COLUMNS) + "\n")
        for run in range(1, args.runs + 1):
            if args.reset_cmd:
                reset = subprocess.run(args.reset_cmd, shell=True, env=env, capture_output=True, text=True)
                if reset.returncode != 0:
                    print(f"eval_task: reset-cmd failed ({reset.returncode}): {reset.stderr.strip()}", file=sys.stderr)
            started = time.time()
            result, raw, failure = run_once(args, command, env, work)
            elapsed = time.time() - started
            name = f"{task['id']}-{args.surface}-{args.model}-{run}"
            with open(os.path.join(raw_dir, name + ".json"), "w") as handle:
                handle.write(raw)
            if result is None:
                row = dict(success=False, turns=0, input_tokens=0, cache_creation=0, cache_read=0,
                           output_tokens=0, cost_usd=0.0, duration_s=round(elapsed, 1), answer=failure)
            else:
                usage = result.get("usage") or {}
                answer = str(result.get("result", ""))
                row = dict(
                    success=(not result.get("is_error", False)) and norm(needle) in norm(answer),
                    turns=result.get("num_turns", 0),
                    input_tokens=usage.get("input_tokens", 0),
                    cache_creation=usage.get("cache_creation_input_tokens", 0),
                    cache_read=usage.get("cache_read_input_tokens", 0),
                    output_tokens=usage.get("output_tokens", 0),
                    cost_usd=result.get("total_cost_usd", 0.0),
                    duration_s=round(result.get("duration_ms", elapsed * 1000) / 1000, 1),
                    answer=answer)
            row["answer"] = " ".join(row["answer"].split())[:80]
            row.update(date=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), task=task["id"],
                       platform=args.platform, surface=args.surface, model=args.model, run=run)
            out.write("\t".join(str(row[c]).replace("\t", " ") for c in COLUMNS) + "\n")
            out.flush()
            stats[(args.surface, args.model)].append(row)
            print(f"run {run}: success={row['success']} turns={row['turns']} answer={row['answer']!r}")

    print("\nsurface  model  success  mean_turns  mean_input_tokens  mean_cost_usd")
    for (surface, model), rows in stats.items():
        n = len(rows)
        wins = sum(1 for r in rows if r["success"])
        tokens = sum(r["input_tokens"] + r["cache_creation"] + r["cache_read"] for r in rows) / n
        print(f"{surface}  {model}  {wins}/{n}  {sum(r['turns'] for r in rows) / n:.1f}  {tokens:.0f}  "
              f"{sum(r['cost_usd'] for r in rows) / n:.4f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

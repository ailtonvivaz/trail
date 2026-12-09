#!/usr/bin/env python3
"""Token breakdown of a saved tools/call result by JSON key (two levels deep).

Usage: breakdown.py RESULT.json [depth]
Tokens via count_tokens.count (tiktoken o200k_base proxy). Sizes are of each value's compact JSON.
"""
import json
import sys

from count_tokens import count


def compact(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def walk(value, path: str, depth: int, total: int) -> None:
    if not isinstance(value, dict) or depth == 0:
        return
    for key, child in sorted(value.items(), key=lambda item: -count(compact(item[1]))):
        tokens = count(compact(child)) + count(json.dumps(key)) + 1
        kind = f"[{len(child)}]" if isinstance(child, list) else ""
        print(f"{tokens:>6} {tokens * 100 // max(total, 1):>3}%  {path}{key}{kind}")
        if isinstance(child, list) and child and isinstance(child[0], dict) and depth > 1:
            first = count(compact(child[0]))
            print(f"{'':>12}  {path}{key}[0] = {first} tok, keys: {','.join(child[0].keys())}")
        walk(child, path + key + ".", depth - 1, total)


def main() -> None:
    with open(sys.argv[1]) as handle:
        result = json.load(handle)
    structured = result.get("structuredContent", result)
    total = count(compact(structured))
    print(f"{total:>6} 100%  (structuredContent) {sys.argv[1]}")
    walk(structured, "", int(sys.argv[2]) if len(sys.argv) > 2 else 2, total)


if __name__ == "__main__":
    main()

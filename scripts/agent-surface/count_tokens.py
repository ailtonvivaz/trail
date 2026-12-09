#!/usr/bin/env python3
"""Count tokens of files or stdin, reproducibly and offline after the first run.

Method: tiktoken `o200k_base` (the public BPE closest to current frontier tokenizers).
Claude's tokenizer is not public; Anthropic's count_tokens API would need the content
sent out, so this is a proxy. Use it for RELATIVE comparison; absolute Claude counts
run roughly 10-30% higher on JSON-heavy text. Also prints bytes and chars.

Usage: count_tokens.py FILE...        (one line per file + total)
       ... | count_tokens.py -        (stdin)
"""
import sys
import tiktoken

ENC = tiktoken.get_encoding("o200k_base")


def count(text: str) -> int:
    return len(ENC.encode(text, disallowed_special=()))


def main() -> None:
    paths = sys.argv[1:] or ["-"]
    total = 0
    for path in paths:
        if path == "-":
            text = sys.stdin.read()
        else:
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        tokens = count(text)
        total += tokens
        print(f"{tokens:>8} tok {len(text.encode('utf-8')):>9} B  {path}")
    if len(paths) > 1:
        print(f"{total:>8} tok  TOTAL")


if __name__ == "__main__":
    main()

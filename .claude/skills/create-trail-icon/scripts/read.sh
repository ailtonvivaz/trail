#!/bin/bash
# read.sh <reader folder made by blind.sh> [model]
# One blind reading, printed as a table, by a Claude that starts in that folder with no project, memory, settings or
# conversation. A subagent of the session that drew the icons is not blind. Run two at a time for a second opinion.
set -euo pipefail
cd "$1"
exec claude -p --model "${2:-sonnet}" --setting-sources "" --strict-mcp-config --disable-slash-commands --no-session-persistence --tools Read \
  --system-prompt "You are a person looking at icons for the first time. Answer honestly from first impression. Be blunt." \
  "Read ./candidates.png (numbered icons, the number is below-left of each), ./candidates-small.png (the same ones, same order, at the size they are really used) and ./existing.png (icons already in the same product). They come from a desktop tool for developers of phone apps and have no text. First say in one line everything you already know about this product or these icons, or 'nothing'. Then, one table row per candidate: what you literally see; what you expect to open if you click it (first and second guess); what it wrongly looks like; whether it survives small; which existing icons, by number, it could be confused with; drawing quality 1-5 with the defect. No other text."

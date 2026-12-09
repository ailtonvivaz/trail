#!/usr/bin/env bash
# Every AGENTS.md in the repository (tracked or new, outside build output and vendored code) has a sibling
# CLAUDE.md that is a symlink to it, so every coding agent reads the same area guide.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

failures=0
while IFS= read -r guide; do
    dir="$(dirname "$guide")"
    link="$dir/CLAUDE.md"
    if [[ ! -L "$link" ]]; then
        echo "error: $guide has no sibling CLAUDE.md symlink (cd $dir && ln -s AGENTS.md CLAUDE.md)" >&2
        failures=$((failures + 1))
    elif [[ "$(readlink "$link")" != "AGENTS.md" ]]; then
        echo "error: $link points to '$(readlink "$link")', not AGENTS.md" >&2
        failures=$((failures + 1))
    fi
done < <(git ls-files --cached --others --exclude-standard -- 'AGENTS.md' '**/AGENTS.md' \
    | grep -Ev '(^|/)\.build/|^native/vendor/' | sort -u)

if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
echo "AGENTS.md guides: every one has a CLAUDE.md symlink."

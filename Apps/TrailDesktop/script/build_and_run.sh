#!/usr/bin/env bash
# Builds Trail Desktop (build.sh) and opens it (run.sh); arguments go to run.sh.
set -euo pipefail
DIR="$(dirname "${BASH_SOURCE[0]}")"
"$DIR/build.sh"
exec "$DIR/run.sh" "$@"

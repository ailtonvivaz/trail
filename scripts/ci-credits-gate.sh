#!/usr/bin/env bash
# Gate: Credits.rtf (About panel) must match what generate-credits.py produces from
# THIRD_PARTY_LICENSES.txt. Fails when the committed .rtf is stale.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -I "$here/generate-credits.py" --check

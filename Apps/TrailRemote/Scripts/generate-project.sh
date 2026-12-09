#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen is required to generate TrailRemote.xcodeproj" >&2
  exit 1
fi

# The Apple team comes from Apps/Signing.xcconfig; TRAIL_DEVELOPMENT_TEAM fills its local override.
bash "$ROOT_DIR/../../scripts/write-signing-local.sh"

exec xcodegen generate \
  --spec "$ROOT_DIR/project.yml" \
  --project "$ROOT_DIR"

#!/usr/bin/env bash
# Prepare the host tool before SwiftPM runs its build commands in a sandbox.
# Keep this separate from the daemon's build, including when targeting iOS.
set -euo pipefail
cd "$(dirname "$0")/../rust"
command -v cargo >/dev/null 2>&1 || PATH="$HOME/.cargo/bin:$PATH"
cargo build --locked --target-dir target/icons-build -p trail-icons --bin trail-icons

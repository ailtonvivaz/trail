#!/usr/bin/env bash
# Fails when a Mach-O binary does not declare the running minimum Trail promises.
#
# Trail is built with Xcode 27 and the macOS 27 SDK but runs on macOS 26.3 and up.
# That promise lives in exactly two places —
# Package.swift and Apps/TrailDesktop/project.yml — and nothing but the shipped
# LC_BUILD_VERSION proves either one survived the last edit.
set -euo pipefail

EXPECTED_MINIMUM="26.3"
binary="${1:?usage: ci-deployment-target-gate.sh <mach-o binary>}"

if [[ ! -f "$binary" ]]; then
  echo "No binary to check at $binary" >&2
  exit 1
fi

minos="$(otool -l "$binary" \
  | awk '/LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }')"

if [[ -z "$minos" ]]; then
  echo "$binary carries no LC_BUILD_VERSION minos" >&2
  exit 1
fi

if [[ "$minos" != "$EXPECTED_MINIMUM" ]]; then
  echo "$binary declares minos $minos; Trail promises $EXPECTED_MINIMUM" >&2
  exit 1
fi

echo "$binary declares minos $minos"

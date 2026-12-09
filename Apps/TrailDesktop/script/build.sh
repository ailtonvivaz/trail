#!/usr/bin/env bash
# Builds Trail Desktop (Debug) into Xcode's central DerivedData: generates the project, packages the
# Android runner (skip with TRAIL_DESKTOP_SKIP_ANDROID_RUNNER=1) and builds. Opens nothing.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_xcode.sh"

measure_step "generate Xcode project" "$ROOT_DIR/Scripts/generate-project.sh"
if [[ "${TRAIL_DESKTOP_SKIP_ANDROID_RUNNER:-0}" != "1" ]]; then
  (
    cd "$NEXT_ROOT/android"
    measure_step "package Android runner" ./gradlew :app:packageRunnerArtifact
  )
fi
measure_step "Xcode build" xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildTimingSummary build

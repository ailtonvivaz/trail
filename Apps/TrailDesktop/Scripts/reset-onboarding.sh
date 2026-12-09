#!/usr/bin/env bash
# Shows "Welcome to Trail" again on the next launch of every Debug build (all worktrees share the
# onboarding state in the `app.vivaz.Trail.dev` domain, see OnboardingController.debugSuite).
# Release is untouched. For a single run instead: launch with `-onboarding.completed NO`.
set -euo pipefail
DOMAIN="app.vivaz.Trail.dev"
for key in onboarding.completed onboarding.skippedPlatforms; do
  defaults delete "$DOMAIN" "$key" 2>/dev/null || true
done
echo "Onboarding reset for every Debug build ($DOMAIN). Quit and reopen the Debug Trail to see it."

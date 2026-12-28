#!/usr/bin/env bash
# Whether packages.yml has something to rehearse, as its output `package`. When in doubt, it has.
set -euo pipefail

skip() {
  echo "$1" | tee -a "$GITHUB_STEP_SUMMARY"
  echo "package=false" >> "$GITHUB_OUTPUT"
  exit
}

case "$GITHUB_EVENT_NAME" in
  schedule)
    # Two hours more than a day: GitHub starts a scheduled run late.
    age=$(( $(date +%s) - $(git log -1 --format=%ct) ))
    if (( age > 26 * 3600 )); then skip "Nothing reached main since the last night."; fi
    ;;
  pull_request)
    # GitHub's path filter reads the whole pull request, so every push of one that touched the packaging gets here.
    # What counts is what changed since its packages last passed.
    runs="repos/$GITHUB_REPOSITORY/actions/workflows/packages.yml/runs"
    passed="$(gh api --method GET "$runs" -f event=pull_request -f status=success -f branch="$BRANCH" -f per_page=30 \
      --jq "[.workflow_runs[] | select(any(.pull_requests[]; .number == $PR))][0].head_sha // empty" || true)"
    if [[ "$passed" =~ ^[0-9a-f]{40}$ ]] && git fetch --quiet --depth=1 origin "$passed" "$HEAD" &&
       git diff --quiet "$passed" "$HEAD" -- .github/workflows/packages.yml scripts/package-cli.py \
         scripts/install.sh scripts/install.ps1 scripts/test-install.ps1 scripts/ci-packaging-news.sh \
         rust/crates/trail-cli/src/launcher.rs rust/crates/trail-cli/Cargo.toml rust/crates/trail-client/src/installation; then
      skip "The packaging is the one that passed at ${passed:0:8}."
    fi
    ;;
esac
echo "package=true" >> "$GITHUB_OUTPUT"

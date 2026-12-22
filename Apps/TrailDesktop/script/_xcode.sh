# Shared by build.sh and run.sh (sourced, not run): the Xcode project and its arguments.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NEXT_ROOT="$(cd "$ROOT_DIR/../.." && pwd)"
PROJECT="$ROOT_DIR/TrailDesktop.xcodeproj"
APP_NAME="Trail"
XCODEBUILD_ARGS=(
  -project "$PROJECT"
  -scheme TrailDesktop
  -configuration Debug
  # A worktree's freshly generated project has no plugin/macro approval yet (the OpenAPI generator
  # is this repo's own dependency); without these, xcodebuild fails "Validate plug-in".
  -skipPackagePluginValidation
  -skipMacroValidation
)
# The app with the Rust daemon: TRAIL_RUST_TRAILD=<path of its traild> build.sh (bundle-traild.sh).
if [[ -n "${TRAIL_RUST_TRAILD:-}" ]]; then
  XCODEBUILD_ARGS+=("TRAIL_RUST_TRAILD=$TRAIL_RUST_TRAILD")
fi

measure_step() {
  local label="$1"
  shift
  echo "Trail Desktop — $label" >&2
  /usr/bin/time -p "$@"
}

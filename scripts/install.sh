#!/bin/sh
# Installs the Trail command line on Linux, for this user only:
#
#   curl -fsSL https://github.com/ailtonvivaz/trail/releases/latest/download/install.sh | sh
#
# TRAIL_VERSION=X.Y.Z installs that version instead of the latest.
# The program goes to ~/.local/lib/trail and the command to ~/.local/bin/trail. No sudo.
set -eu

fail() {
  echo "error: $*" >&2
  exit 1
}

# Everything is inside a function called on the last line: a download cut in half runs nothing.
main() {
  [ "$(uname -s)" = Linux ] || fail "This installer is for Linux. On a Mac: brew install --cask ailtonvivaz/tap/trail"
  case "$(uname -m)" in
    x86_64 | amd64) machine=x86_64 ;;
    *) fail "Trail has no package for $(uname -m) yet." ;;
  esac
  for tool in curl tar sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is required."
  done

  releases="${TRAIL_RELEASES_URL:-https://github.com/ailtonvivaz/trail/releases}"
  if [ -n "${TRAIL_VERSION:-}" ]; then
    source="$releases/download/v${TRAIL_VERSION#v}"
  else
    source="$releases/latest/download"
  fi
  library="$HOME/.local/lib/trail"
  link="$HOME/.local/bin/trail"
  # A file that is not a link was not put there by Trail.
  if [ -e "$link" ] && [ ! -L "$link" ]; then
    fail "$link exists and is not Trail's. Move it and run the installer again."
  fi

  mkdir -p "$HOME/.local/lib" "$HOME/.local/bin"
  # Beside the destination, so that the last step is a rename.
  work="$(mktemp -d "$HOME/.local/lib/.trail-install.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  trap 'exit 1' HUP INT TERM

  archive="trail-linux-$machine.tar.gz"
  echo "Downloading Trail..."
  fetch "$source/$archive" "$work/$archive"
  fetch "$source/$archive.sha256" "$work/$archive.sha256"
  (cd "$work" && sha256sum -c "$archive.sha256" >/dev/null 2>&1) \
    || fail "The download does not match its checksum. Nothing was installed."

  mkdir "$work/new"
  tar -xzf "$work/$archive" -C "$work/new" --strip-components 1
  version="$("$work/new/trail" --version)" || fail "This package does not run on this system. Nothing was installed."

  # A daemon that is running keeps its own files until a newer command replaces it.
  if [ -e "$library" ]; then mv "$library" "$work/old"; fi
  if ! mv "$work/new" "$library"; then
    if [ -e "$work/old" ]; then mv "$work/old" "$library"; fi
    fail "Trail could not be installed in $library."
  fi
  ln -sfn "$library/trail" "$link"

  echo "Installed ${version%% (*}"
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) echo "Next: trail doctor" ;;
    *)
      # shellcheck disable=SC2016 # Shown as it goes in the profile.
      echo 'Add this line to your shell profile, then open a new terminal and run: trail doctor'
      # shellcheck disable=SC2016
      echo '  export PATH="$HOME/.local/bin:$PATH"'
      ;;
  esac
}

fetch() {
  case "$1" in
    https://*) curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$2" "$1" || fail "Could not download $1" ;;
    # A folder on this computer, to try a package before it is published.
    file://*) curl -fsS -o "$2" "$1" || fail "Could not read $1" ;;
    *) fail "Trail is only downloaded over HTTPS." ;;
  esac
}

main "$@"

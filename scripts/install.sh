#!/bin/sh
# Installs the Trail command line on Linux, for this user only:
#
#   installer=$(curl -qfsSL --proto '=https' https://github.com/ailtonvivaz/trail/releases/latest/download/install.sh) && sh -c "$installer"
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
  [ "$(uname -s)" = Linux ] || fail "This installer is for Linux. On a Mac, run brew install --cask ailtonvivaz/tap/trail"
  case "$(uname -m)" in
    x86_64 | amd64) machine=x86_64 ;;
    *) fail "This installer requires x86_64 Linux. This system uses $(uname -m)." ;;
  esac
  for tool in curl tar sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || fail "Install $tool and run the installer again."
  done

  requested=
  created_link=no
  releases="${TRAIL_RELEASES_URL:-https://github.com/ailtonvivaz/trail/releases}"
  if [ -n "${TRAIL_VERSION:-}" ]; then
    requested=${TRAIL_VERSION#v}
    case "$requested" in
      *[!0-9.]* | .* | *. | *..* | *.*.*.*) fail "Use X.Y.Z for TRAIL_VERSION." ;;
      *.*.*) source="$releases/download/v$requested" ;;
      *) fail "Use X.Y.Z for TRAIL_VERSION." ;;
    esac
  else
    source="$releases/latest/download"
  fi
  library="$HOME/.local/lib/trail"
  link="$HOME/.local/bin/trail"
  if [ -L "$library" ] || { [ -e "$library" ] && ! is_package "$library"; }; then
    fail "$library already exists. Move or rename it and run the installer again."
  fi
  if [ -L "$link" ]; then
    [ "$(readlink "$link")" = "$library/trail" ] || fail "$link points to another installation."
  elif [ -e "$link" ]; then
    fail "$link already exists. Move or rename it and run the installer again."
  fi

  mkdir -p "$HOME/.local/lib" "$HOME/.local/bin"
  # Beside the destination, so that the last step is a rename.
  work="$(mktemp -d "$HOME/.local/lib/.trail-install.XXXXXX")"
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM

  archive="trail-linux-$machine.tar.gz"
  echo "Downloading Trail..."
  fetch "$source/$archive" "$work/$archive"
  fetch "$source/$archive.sha256" "$work/$archive.sha256"
  # Compare the complete checksum line produced by package-cli.py.
  actual="$(cd "$work" && sha256sum "$archive")"
  [ "$(cat "$work/$archive.sha256")" = "$actual" ] \
    || fail "Checksum verification failed. Nothing was installed. Download Trail again."

  tar -xzf "$work/$archive" -C "$work"
  new="$work/trail-linux-$machine"
  is_package "$new" \
    || fail "The Trail package is incomplete. Download Trail again."
  version="$("$new/trail" --version)" || fail "Could not run Trail on this system. Nothing was installed."
  if [ -n "$requested" ] && [ "${version%% (*}" != "trail $requested" ]; then
    fail "The package does not contain Trail $requested."
  fi

  # Create the link before replacing an existing installation. Never overwrite a different command.
  if [ ! -L "$link" ]; then
    ln -s "$library/trail" "$link"
    created_link=yes
  fi
  if [ -e "$library" ]; then mv "$library" "$work/old"; fi
  mv "$new" "$library" || fail "Trail could not be installed in $library."

  echo "Installed ${version%% (*}"
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) echo "Run trail doctor to check your setup." ;;
    *)
      echo 'Add this line to your shell profile to put trail on your PATH.'
      # shellcheck disable=SC2016
      echo '  export PATH="$HOME/.local/bin:$PATH"'
      echo 'Then open a new terminal and run trail doctor to check your setup.'
      ;;
  esac
}

is_package() {
  [ -f "$1/trail" ] && [ -x "$1/trail" ] && [ -f "$1/traild" ] && [ -x "$1/traild" ] &&
    [ -d "$1/runners/android/Artifacts" ]
}

cleanup() {
  if [ ! -e "$library" ]; then
    if [ -d "$work/old" ]; then
      mv "$work/old" "$library" || fail "Recover the previous installation from $work/old."
    elif [ "$created_link" = yes ]; then
      rm -f "$link"
    fi
  fi
  rm -rf "$work"
}

fetch() {
  case "$1" in
    https://*) curl -qfsSL --proto '=https' --tlsv1.2 --retry 3 -o "$2" "$1" || fail "Could not download $1" ;;
    # A folder on this computer, to try a package before it is published.
    file:///*) curl -qfsS -o "$2" "$1" || fail "Could not read $1" ;;
    *) fail "Use an HTTPS URL for TRAIL_RELEASES_URL." ;;
  esac
}

main "$@"

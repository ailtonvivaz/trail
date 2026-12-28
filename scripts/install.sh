#!/bin/sh
# Installs the Trail command line on Linux, for this user only:
#
#   installer=$(curl -qfsSL --proto '=https' https://gettrail.dev/install.sh) && sh -c "$installer"
#
# TRAIL_VERSION=X.Y.Z selects a release. A downgrade requires an explicit version.
# TRAIL_ARCHIVE_SHA256 pins the archive to a trusted SHA-256 digest.
# The program goes to ~/.local/lib/trail and the command to ~/.local/bin/trail. No sudo.
set -eu

fail() {
  echo "error: $*" >&2
  exit 1
}

# Keep the call at the end of the file. A partial download must never start an installation.
main() {
  [ "$(uname -s)" = Linux ] || fail "This installer is for Linux. On a Mac, run brew install --cask ailtonvivaz/tap/trail"
  case "$(uname -m)" in
    x86_64 | amd64) package=trail-linux-x86_64 ;;
    *) fail "This installer requires x86_64 Linux. This system uses $(uname -m)." ;;
  esac
  case "${HOME:-}" in /*) ;; *) fail "Set HOME to an absolute path before installing Trail." ;; esac
  for tool in curl tar sha256sum flock awk od cmp wc; do
    command -v "$tool" >/dev/null 2>&1 || fail "Install $tool and run the installer again."
  done

  umask 077
  export LC_ALL=C
  unset TAR_OPTIONS
  pin=
  if [ "${TRAIL_ARCHIVE_SHA256+x}" = x ]; then
    [ "${#TRAIL_ARCHIVE_SHA256}" = 64 ] || fail "TRAIL_ARCHIVE_SHA256 must contain 64 hexadecimal characters."
    case "$TRAIL_ARCHIVE_SHA256" in *[!a-fA-F0-9]*) fail "TRAIL_ARCHIVE_SHA256 must contain 64 hexadecimal characters." ;; esac
    pin="$(printf %s "$TRAIL_ARCHIVE_SHA256" | tr 'A-F' 'a-f')"
  fi
  library="$HOME/.local/lib/trail"
  link="$HOME/.local/bin/trail"
  mkdir -p "$HOME/.local/lib" "$HOME/.local/bin"
  # The lock lives outside the installation. The kernel releases it even after a crash.
  lock="$HOME/.local/lib/.trail-install.lock"
  if [ -L "$lock" ] || { [ -e "$lock" ] && [ ! -f "$lock" ]; }; then fail "Invalid lock file at $lock."; fi
  exec 9>>"$lock"
  flock -n 9 || fail "Another Trail installer is running. Try again when it finishes."

  previous=null
  desktop=false
  installed=
  if [ -e "$library" ] || [ -L "$library" ]; then
    read_installation || fail "$library is not a managed Trail installation. Check the folder before installing."
  fi
  if [ -L "$link" ]; then
    [ "$(readlink "$link")" = "$library/trail" ] || fail "$link points to another installation."
  elif [ -e "$link" ]; then
    fail "$link already exists. Move or rename it and run the installer again."
  fi

  work="$(mktemp -d "$HOME/.local/lib/.trail-install.XXXXXX")"
  staged=
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  download
  unpack
  verify_version "$new/trail"
  if [ -z "$requested" ]; then check_downgrade "$version"; fi

  # A repeat download also repairs a missing executable or a damaged Runner.
  if [ -z "$installed" ] || ! matches_current; then
    activate
  fi

  echo "Installed trail $version"
  if found="$(command -v trail)" && [ "$found" != "$link" ]; then
    if [ "$found" = "$library/trail" ]; then
      echo "Run trail doctor to check your setup."
    else
      echo "Another trail command is on PATH. To run this installation, use $library/trail."
    fi
    return
  fi
  if [ ! -L "$link" ]; then ln -s "$library/trail" "$link"; fi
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

valid_version() {
  case "$1" in *[!0-9.]*) return 1 ;; esac
  # Match the client's three canonical unsigned 64-bit components without rounding in awk.
  awk -v version="$1" 'BEGIN {
    if (split(version, parts, "[.]") != 3) exit 1
    for (i = 1; i <= 3; i++) {
      part = parts[i]
      if (part !~ /^(0|[1-9][0-9]*)$/ || length(part) > 20 ||
          (length(part) == 20 && ("v" part) > "v18446744073709551615")) exit 1
    }
  }'
}

check_downgrade() {
  if [ -z "$installed" ] || [ -n "${TRAIL_VERSION:-}" ]; then return; fi
  awk -v candidate="$1" -v current="$installed" 'BEGIN {
    split(candidate, a, "[.]")
    split(current, b, "[.]")
    for (i = 1; i <= 3; i++) {
      if (length(a[i]) != length(b[i])) exit (length(a[i]) < length(b[i]))
      if (("v" a[i]) != ("v" b[i])) exit (("v" a[i]) < ("v" b[i]))
    }
  }' || fail "Trail $installed is newer. Set TRAIL_VERSION=$1 to install the older release."
}

https() {
  curl -qfsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 --retry 3 "$@"
}

download() {
  releases="${TRAIL_RELEASES_URL:-https://github.com/ailtonvivaz/trail/releases}"
  releases=${releases%/}
  requested=${TRAIL_VERSION:-}
  requested=${requested#v}
  case "$releases" in
    https://*)
      # Resolve latest once, so the archive and its checksum always come from the same tag.
      if [ -z "${TRAIL_VERSION:-}" ]; then
        latest="$(https --head --output /dev/null --write-out '%{url_effective}' "$releases/latest")" ||
          fail "Could not find the latest Trail release."
        requested=${latest##*/tag/v}
        valid_version "$requested" || fail "Could not identify the latest Trail release."
        check_downgrade "$requested"
      fi
      ;;
    file:///*) ;; # Local packages for offline verification.
    *) fail "Use an HTTPS URL for TRAIL_RELEASES_URL." ;;
  esac
  if [ -n "$requested" ] || [ -n "${TRAIL_VERSION:-}" ]; then
    valid_version "$requested" || fail "The release version must be X.Y.Z."
    source="$releases/download/v$requested"
  else
    source="$releases/latest/download"
  fi

  echo "Downloading Trail..."
  archive="$package.tar.gz"
  for name in "$archive" "$archive.sha256"; do
    case "$source" in
      https://*) https -o "$work/$name" "$source/$name" || fail "Could not download $source/$name" ;;
      file:///*) curl -qfsS -o "$work/$name" "$source/$name" || fail "Could not read $source/$name" ;;
    esac
  done
  actual="$(cd "$work" && sha256sum "$archive")"
  [ "$(cat "$work/$archive.sha256")" = "$actual" ] ||
    fail "Checksum verification failed. Nothing was installed. Download Trail again."
  digest=${actual%% *}
  [ -z "$pin" ] || [ "$pin" = "$digest" ] || fail "The archive does not match TRAIL_ARCHIVE_SHA256."
}

verify_binary() {
  [ -x "$new/$1" ] || fail "$1 is not executable."
  # ELF identification, then e_type (executable or PIE) and e_machine (EM_X86_64).
  header="$(od -An -v -N20 -tx1 "$new/$1" | tr -d ' \n')"
  case "${#header}:$header" in
    40:7f454c46020101*0[23]003e00) ;;
    *) fail "$1 is not an x86_64 Linux executable." ;;
  esac
}

unpack() {
  runner=runners/android/Artifacts/trail-runner-android
  files="trail traild LICENSE NOTICE THIRD_PARTY_LICENSES.txt TRAIL-RUST-LICENSES.txt $runner.apk $runner.manifest.json"
  # Reject links and special files before extracting. Only request the package's known members.
  tar -tvzf "$work/$archive" > "$work/members"
  awk '$0 !~ /^[-d]/ { exit 1 }' "$work/members" || fail "Unexpected file type in the Trail package."
  set --
  for file in $files; do set -- "$@" "$package/$file"; done
  tar -xzf "$work/$archive" -C "$work" "$@" || fail "The Trail package is incomplete. Download Trail again."
  new="$work/$package"
  for file in $files; do
    if [ ! -f "$new/$file" ] || [ ! -s "$new/$file" ] || [ -L "$new/$file" ]; then fail "Invalid package file $file."; fi
  done
  verify_binary trail
  verify_binary traild
  apk="$(cd "$new" && sha256sum "$runner.apk")"
  manifest="$new/$runner.manifest.json"
  grep -qx ' *"formatVersion": *1, *' "$manifest" || fail "Invalid Android Runner manifest."
  grep -qx ' *"apk": *"trail-runner-android\.apk", *' "$manifest" || fail "Invalid Android Runner manifest."
  expected="$(sed -n 's/^ *"apkSHA256": *"\([0-9a-f]*\)",* *$/\1/p' "$new/$runner.manifest.json")"
  [ "${apk%% *}" = "$expected" ] || fail "The Android Runner does not match its manifest."
}

verify_version() {
  output="$(TRAIL_HOME="$work/check" TRAIL_COMMAND_LINK_DIR="$work/bin" "$1" --version)" ||
    fail "Could not run Trail on this system."
  version=${output%% (*}
  case "$version" in "trail "*) version=${version#trail } ;; *) fail "Could not read the Trail version." ;; esac
  valid_version "$version" || fail "Could not read the Trail version."
  [ -z "$requested" ] || [ "$version" = "$requested" ] || fail "The package does not contain Trail $requested."
}

# Accept only the flat, scalar schema written by the installer. No paths, escapes or
# nested values are valid in these fields. Reject duplicate keys before reading intent.
read_receipt() {
  [ "$(wc -c < "$receipt")" -le 16384 ] || return 1
  awk -v active="\"$active\"" '
    function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
    function boolean(s) { return s == "true" || s == "false" }
    function hex_string(s, n) { return length(s) == n + 2 && s ~ /^"[0-9a-f]+"$/ }
    { text = text $0 " " }
    END {
      if (!sub(/^[ \t\r\n]*\{/, "", text) || !sub(/\}[ \t\r\n]*$/, "", text)) exit 1
      count = split(text, pairs, /[,]/)
      for (i = 1; i <= count; i++) {
        if (split(pairs[i], pair, /[:]/) != 2) exit 1
        key = trim(pair[1])
        if (key !~ /^"[a-zA-Z0-9]+"$/) exit 1
        key = substr(key, 2, length(key) - 2)
        if (key in field) exit 1
        field[key] = trim(pair[2])
      }
      if (count != (("previous" in field) ? 9 : 8) ||
          field["schemaVersion"] !~ /^1$/ || field["source"] != "\"native\"" ||
          field["active"] != active || !hex_string(field["archiveSha256"], 64) ||
          field["version"] !~ /^"[0-9.]+"$/ || !boolean(field["pathAdded"]) ||
          !boolean(field["cliRequested"]) || !boolean(field["desktopRequested"]) ||
          (field["cliRequested"] == "false" && field["desktopRequested"] == "false")) exit 1
      if ("previous" in field && field["previous"] != "null" &&
          (!hex_string(field["previous"], 32) || field["previous"] == active)) exit 1
      print substr(field["version"], 2, length(field["version"]) - 2), field["desktopRequested"],
            field["cliRequested"], substr(field["archiveSha256"], 2, 64)
    }
  ' "$receipt"
}

# The only paths the installer follows inside the root are its three fixed, relative links.
read_installation() {
  [ -d "$library" ] && [ ! -L "$library" ] &&
    [ -d "$library/versions" ] && [ ! -L "$library/versions" ] &&
    [ "$(readlink "$library/trail")" = current/trail ] &&
    [ "$(readlink "$library/installation.json")" = current/installation.json ] || return 1
  target="$(readlink "$library/current")" || return 1
  active=${target#versions/}
  case "$active" in *[!a-f0-9]*) return 1 ;; esac
  [ "${#active}" = 32 ] && [ "$target" = "versions/$active" ] &&
    [ ! -L "$library/$target" ] && [ -d "$library/$target" ] || return 1
  receipt="$library/$target/installation.json"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  values="$(read_receipt)" || return 1
  read -r installed desktop cli recorded_digest <<EOF
$values
EOF
  valid_version "$installed" || return 1
  previous="\"$active\""
}

matches_current() {
  [ "$version" = "$installed" ] && [ "$recorded_digest" = "$digest" ] && [ "$cli" = true ] || return 1
  for directory in runners runners/android runners/android/Artifacts; do
    [ ! -L "$library/current/$directory" ] || return 1
  done
  [ -x "$library/current/trail" ] && [ -x "$library/current/traild" ] || return 1
  for file in $files; do
    [ -f "$library/current/$file" ] && [ ! -L "$library/current/$file" ] &&
      cmp -s "$new/$file" "$library/current/$file" || return 1
  done
}

activate() {
  id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [ "${#id}" = 32 ] || fail "Could not allocate an installation directory."
  cat > "$new/installation.json" <<EOF
{
  "schemaVersion": 1,
  "source": "native",
  "version": "$version",
  "active": "$id",
  "archiveSha256": "$digest",
  "cliRequested": true,
  "desktopRequested": $desktop,
  "pathAdded": false,
  "previous": $previous
}
EOF
  if [ -z "$installed" ]; then
    root="$work/install"
    mkdir -p "$root/versions"
    ln -s current/trail "$root/trail"
    ln -s current/installation.json "$root/installation.json"
  else
    root="$library"
  fi
  if [ -e "$root/versions/$id" ] || [ -L "$root/versions/$id" ]; then fail "The installation directory is in use."; fi
  mv "$new" "$root/versions/$id"
  if [ -n "$installed" ]; then staged="$root/versions/$id"; fi
  ln -s "versions/$id" "$work/current"
  # A single rename selects the binaries, resources and receipt together. A running daemon may
  # still use an older generation, so never overwrite or delete one during installation.
  if mv --version >/dev/null 2>&1; then
    mv -Tf "$work/current" "$root/current"
  else
    mv -fh "$work/current" "$root/current"
  fi
  if [ -z "$installed" ]; then mv "$root" "$library"; fi
  staged=
}

cleanup() {
  # A signal may arrive just after rename. Discard a staged upgrade only if the old selector
  # is still in place under the install lock.
  if [ -n "$staged" ] && [ "$(readlink "$library/current")" = "$target" ]; then
    rm -rf "$staged"
  fi
  rm -rf "$work"
}

main "$@"

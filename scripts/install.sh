#!/bin/bash
# Install or update Kodama on a Mac from Terminal:
#   curl -fsSL https://raw.githubusercontent.com/rahul-connect/kodama/main/scripts/install.sh | bash
#
# What it does:
#   1. downloads the latest Kodama-macOS.dmg and Kodama-SHA256.txt from GitHub Releases;
#   2. checks the DMG's SHA-256 against that file (stops if it does not match);
#   3. copies Kodama.app to /Applications, replacing an older copy (Kodama is quit first if it is running);
#   4. removes the quarantine attribute, so macOS does not stop the first open (Kodama isn't notarized);
#   5. opens Kodama.
# Safe to run again (it installs the newest version over the old one). It uses sudo only when /Applications is not
# writable for you, and says so first. Nothing else on your Mac is changed; your settings and dubs are kept.
set -euo pipefail

REPO="rahul-connect/kodama"
BASE="https://github.com/$REPO/releases/latest/download"
DMG_NAME="Kodama-macOS.dmg"
SUMS_NAME="Kodama-SHA256.txt"
DEST="/Applications"
APP="$DEST/Kodama.app"
BUNDLE_ID="io.github.rahul-connect.kodama"

say() { printf '==> %s\n' "$*"; }
fail() { printf 'Kodama install stopped: %s\n' "$*" >&2; exit 1; }

# Everything runs from main, called on the last line: a script cut off mid-download never runs half.
main() {
  [ "$(uname -s)" = "Darwin" ] || fail "this installer is for macOS. On Windows, download Kodama-Windows.zip from https://github.com/$REPO/releases/latest"
  for tool in curl shasum hdiutil ditto xattr; do
    command -v "$tool" >/dev/null 2>&1 || fail "the macOS tool '$tool' is missing."
  done

  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/kodama-install.XXXXXX")"
  local mnt="$tmp/mnt"
  # always: unmount the DMG and delete the download, also after an error or Ctrl-C
  trap 'hdiutil detach -quiet "'"$mnt"'" >/dev/null 2>&1 || true; rm -rf "'"$tmp"'"' EXIT

  say "Downloading the latest Kodama from GitHub Releases…"
  fetch "$BASE/$SUMS_NAME" "$tmp/$SUMS_NAME"
  fetch "$BASE/$DMG_NAME" "$tmp/$DMG_NAME"

  say "Checking the download (SHA-256)…"
  local want got
  want="$(awk -v f="$DMG_NAME" '$2 == f || $2 == "*" f { print $1; exit }' "$tmp/$SUMS_NAME")"
  [ -n "$want" ] || fail "$SUMS_NAME has no line for $DMG_NAME."
  got="$(shasum -a 256 "$tmp/$DMG_NAME" | awk '{ print $1 }')"
  [ "$want" = "$got" ] || fail "the download does not match its checksum (expected $want, got $got). Nothing was installed; try again."
  say "Checksum OK."

  mkdir -p "$mnt"
  hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$mnt" "$tmp/$DMG_NAME" \
    || fail "could not open the disk image."
  [ -d "$mnt/Kodama.app" ] || fail "the disk image has no Kodama.app."
  local version
  version="$(defaults read "$mnt/Kodama.app/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")"

  quit_running

  # sudo only when /Applications (or the old copy in it) is not writable for this user
  local sudo=""
  if [ ! -w "$DEST" ] || { [ -e "$APP" ] && [ ! -w "$APP" ]; }; then
    say "$DEST needs an administrator password to change. macOS asks for it now (sudo)."
    sudo="sudo"
  fi

  if [ -e "$APP" ]; then
    say "Replacing the Kodama in $DEST with version $version…"
  else
    say "Installing Kodama $version into $DEST…"
  fi
  # copy next to the old app first, then swap: an interrupted copy never leaves a broken Kodama.app
  $sudo rm -rf "$APP.installing"
  $sudo ditto "$mnt/Kodama.app" "$APP.installing"
  $sudo rm -rf "$APP"
  $sudo mv "$APP.installing" "$APP"
  # Gatekeeper's first-open check is skipped for a copy without quarantine (it is a free app, not notarized)
  $sudo xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

  if [ -d "$HOME/Applications/Kodama.app" ]; then
    say "Note: there is another copy in ~/Applications. You can move it to the Bin; the one in $DEST is the new one."
  fi

  say "Opening Kodama…"
  open "$APP" || say "Open Kodama from Applications or Spotlight."
  say "Done: Kodama $version is installed in $DEST."
}

# curl with retries; only https, and a plain message instead of curl's exit code
fetch() {
  curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar \
    -A "Kodama-installer" -o "$2" "$1" \
    || fail "could not download ${1##*/}. Check your internet connection and try again."
}

# A running Kodama is asked to quit (it stops its engine cleanly); the install stops if it does not.
quit_running() {
  pgrep -f "$APP/Contents/MacOS/" >/dev/null 2>&1 || return 0
  say "Quitting the running Kodama…"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 60); do
    pgrep -f "$APP/Contents/MacOS/" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  fail "Kodama is still running (it may be asking about a dub in progress). Quit it, then run this again."
}

main "$@"

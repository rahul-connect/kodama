#!/bin/bash
# Build Kodama from source and install it into /Applications (replacing an older copy; a copy in ~/Applications
# goes to the Trash, so there are never two Kodamas). The repo path is baked in (--dart-define KODAMA_ENGINE_DIR):
# this build runs the engine from this checkout (`uv run engine serve`), not a bundled one.
#   git clone https://github.com/rahul-connect/kodama.git && cd kodama
#   bash app/tool/install_dev_app.sh            # check, build, sign, install
#   bash app/tool/install_dev_app.sh --check    # only check the prerequisites
# Prerequisites (checked first; each missing one is named with how to install it): macOS, Xcode (with its command
# line tools), CocoaPods, Flutter, uv; ffmpeg for dubbing (a warning only).
# Signing: with the "Kodama Local Signing" certificate (tool/make_signing_cert.sh, made here once if missing; macOS
# asks for your login password to trust it), so a rebuild keeps Keychain access; if that fails, ad hoc.
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$APP_DIR")"
NAME="Kodama.app"
DEST="/Applications"
OTHER="$HOME/Applications"
BUNDLE_ID="$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER = //p' "$APP_DIR/macos/Runner/Configs/AppInfo.xcconfig")"

say() { printf '==> %s\n' "$*"; }

# ---------------------------------------------------------------------------------------------------- prerequisites
# The engine and the app look for uv in these folders too (a GUI app has a bare PATH).
export PATH="$PATH:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
missing=()
need() {  # $1 = what, $2 = how to install it
  missing+=("  - $1"$'\n'"      $2")
}

check_prerequisites() {
  [ "$(uname -s)" = "Darwin" ] || { echo "Building Kodama from source needs a Mac (on Windows: tool/build_release_windows.ps1)." >&2; exit 1; }
  if ! xcode-select -p >/dev/null 2>&1; then
    need "Xcode command line tools" "xcode-select --install"
  fi
  # flutter build macos needs the full Xcode (xcodebuild), not only the command line tools
  if ! xcodebuild -version >/dev/null 2>&1; then
    need "Xcode (from the App Store), selected and set up" \
      "install Xcode, then: sudo xcode-select -s /Applications/Xcode.app && sudo xcodebuild -runFirstLaunch"
  fi
  if ! command -v pod >/dev/null 2>&1; then
    need "CocoaPods (Flutter's macOS plugins use it)" "brew install cocoapods"
  fi
  if ! command -v flutter >/dev/null 2>&1; then
    need "Flutter (stable channel)" "brew install --cask flutter   (or https://docs.flutter.dev/get-started/install/macos)"
  fi
  if ! command -v uv >/dev/null 2>&1; then
    need "uv (runs Kodama's Python engine)" "curl -LsSf https://astral.sh/uv/install.sh | sh"
  fi
  if [ ${#missing[@]} -gt 0 ]; then
    echo "Kodama can't be built yet. Missing:" >&2
    printf '%s\n' "${missing[@]}" >&2
    echo "Install them, open a new Terminal window, then run this again." >&2
    exit 1
  fi
  say "Prerequisites: Xcode $(xcodebuild -version | head -1 | awk '{print $2}'), $(flutter --version 2>/dev/null | head -1 | awk '{print $1, $2}'), $(uv --version)"
  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "warning: ffmpeg not found. Kodama builds, but this development build needs it to dub: brew install ffmpeg" >&2
  fi
}

check_prerequisites
[ "${1:-}" = "--check" ] && { say "Everything needed to build Kodama is installed."; exit 0; }

# ---------------------------------------------------------------------------------------------------- build + sign
cd "$APP_DIR"
say "Building Kodama (release) from $REPO…"
flutter build macos --release --dart-define=KODAMA_ENGINE_DIR="$REPO"
SRC="$APP_DIR/build/macos/Build/Products/Release/$NAME"
[ -d "$SRC" ] || { echo "build output not found: $SRC" >&2; exit 1; }

# The stable signature (tool/signing.sh), so a rebuild does not make macOS ask for Keychain access again. No
# certificate yet: make the local self-signed one once; if that does not work, signing.sh signs ad hoc.
# shellcheck source=SCRIPTDIR/signing.sh
source "$APP_DIR/tool/signing.sh"
if [ "$(kodama_identity)" = "-" ]; then
  say "Making the local signing certificate \"$KODAMA_SIGN_IDENTITY\" (once; macOS may ask for your login password)…"
  bash "$APP_DIR/tool/make_signing_cert.sh" \
    || echo "warning: no local certificate (it was not made); this build is signed ad hoc." >&2
fi
kodama_sign "$SRC"

# ---------------------------------------------------------------------------------------------------- install
# A running copy (in either folder) is quit first: it stops its engine cleanly.
quit() {  # $1 = folder
  if pgrep -f "$1/$NAME/Contents/MacOS/" >/dev/null; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do pgrep -f "$1/$NAME/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
  fi
}
quit "$DEST"
quit "$OTHER"

# A copy in ~/Applications goes to the Trash (Put Back works), so only one Kodama is left.
if [ -d "$OTHER/$NAME" ]; then
  osascript -l JavaScript -e 'ObjC.import("Foundation"); function run(a) {
    if (!$.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError($.NSURL.fileURLWithPath(a[0]), null, null))
      throw new Error("not moved") }' "$OTHER/$NAME" >/dev/null && say "Moved the other copy to the Trash: $OTHER/$NAME"
fi

# sudo only when /Applications (or the old copy in it) is not writable for this user
SUDO=""
if [ ! -w "$DEST" ] || { [ -e "$DEST/$NAME" ] && [ ! -w "$DEST/$NAME" ]; }; then
  say "$DEST needs an administrator password to change (sudo)."
  SUDO="sudo"
fi
$SUDO rm -rf "${DEST:?}/$NAME"
$SUDO ditto "$SRC" "$DEST/$NAME"
say "Installed: $DEST/$NAME  (engine: $REPO)"
say "Open it from Finder → Applications, Spotlight or Launchpad."

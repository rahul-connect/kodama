#!/bin/bash
# Dev convenience until M7 (the real installer): build a release Kodama and put it in
# ~/Applications, so it opens from Finder/Spotlight/Launchpad without Terminal.
# The repo path is baked in (--dart-define KODAMA_ENGINE_DIR), so the app finds the engine.
#   app/tool/install_dev_app.sh
# M7a: the app was "AI Dub Studio" before; this script's own old copy of it is quit and removed (its settings,
# keys, jobs and voices move to Kodama on Kodama's first start).
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$APP_DIR")"
NAME="Kodama.app"
OLD_NAME="AI Dub Studio.app"
DEST="$HOME/Applications"
BUNDLE_ID="$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER = //p' "$APP_DIR/macos/Runner/Configs/AppInfo.xcconfig")"

cd "$APP_DIR"
flutter build macos --release --dart-define=KODAMA_ENGINE_DIR="$REPO"
SRC="$APP_DIR/build/macos/Build/Products/Release/$NAME"
[ -d "$SRC" ] || { echo "build output not found: $SRC" >&2; exit 1; }
# M7d: the stable signature (tool/signing.sh), so a rebuild does not make macOS ask for Keychain access again
source "$APP_DIR/tool/signing.sh"
kodama_sign "$SRC"

# A running copy is quit first (it stops its engine cleanly); then the old copy is replaced.
quit() {  # $1 = app folder name, $2 = bundle id
  if pgrep -f "$DEST/$1/Contents/MacOS/" >/dev/null; then
    osascript -e "tell application id \"$2\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do pgrep -f "$DEST/$1/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
  fi
}
quit "$OLD_NAME" com.aidubstudio.aidubStudio
quit "$NAME" io.github.your-username.kodama  # the M7a build before the GitHub user name was set
quit "$NAME" "$BUNDLE_ID"
mkdir -p "$DEST"
rm -rf "${DEST:?}/$OLD_NAME" "${DEST:?}/$NAME"
ditto "$SRC" "$DEST/$NAME"
echo "Installed: $DEST/$NAME  (engine: $REPO)"
echo "Open it from Finder → Applications (your home folder's), Spotlight or Launchpad."

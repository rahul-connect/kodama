#!/bin/bash
# Dev install: build a release Kodama and put it where Kodama is already installed (/Applications or
# ~/Applications; /Applications when it is nowhere yet), replacing that copy, so there are never two Kodamas.
# A second copy in the other folder is moved to the Trash.
# The repo path is baked in (--dart-define KODAMA_ENGINE_DIR), so the app finds the engine.
#   app/tool/install_dev_app.sh
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$APP_DIR")"
NAME="Kodama.app"
BUNDLE_ID="$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER = //p' "$APP_DIR/macos/Runner/Configs/AppInfo.xcconfig")"

cd "$APP_DIR"
flutter build macos --release --dart-define=KODAMA_ENGINE_DIR="$REPO"
SRC="$APP_DIR/build/macos/Build/Products/Release/$NAME"
[ -d "$SRC" ] || { echo "build output not found: $SRC" >&2; exit 1; }
# M7d: the stable signature (tool/signing.sh), so a rebuild does not make macOS ask for Keychain access again
source "$APP_DIR/tool/signing.sh"
kodama_sign "$SRC"

# Where it goes: the folder that already has Kodama (/Applications first), else /Applications.
PLACES=("/Applications" "$HOME/Applications")
DEST=""
for d in "${PLACES[@]}"; do
  if [ -d "$d/$NAME" ]; then DEST="$d"; break; fi
done
DEST="${DEST:-/Applications}"
[ -w "$DEST" ] || [ ! -e "$DEST" ] || { echo "Cannot write to $DEST (an administrator account is needed)." >&2; exit 1; }

# A running copy (in either folder) is quit first: it stops its engine cleanly.
quit() {  # $1 = folder, $2 = bundle id
  if pgrep -f "$1/$NAME/Contents/MacOS/" >/dev/null; then
    osascript -e "tell application id \"$2\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do pgrep -f "$1/$NAME/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
  fi
}
for d in "${PLACES[@]}"; do quit "$d" "$BUNDLE_ID"; done

# The copy in the other folder goes to the Trash (Put Back works), so only one Kodama is left.
for d in "${PLACES[@]}"; do
  if [ "$d" != "$DEST" ] && [ -d "$d/$NAME" ]; then
    osascript -l JavaScript -e 'ObjC.import("Foundation"); function run(a) {
      if (!$.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError($.NSURL.fileURLWithPath(a[0]), null, null))
        throw new Error("not moved") }' "$d/$NAME" >/dev/null && echo "Moved the other copy to the Trash: $d/$NAME"
  fi
done

mkdir -p "$DEST"
rm -rf "${DEST:?}/$NAME"
ditto "$SRC" "$DEST/$NAME"
echo "Installed: $DEST/$NAME  (engine: $REPO)"
echo "Open it from Finder → Applications, Spotlight or Launchpad."

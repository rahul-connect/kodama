#!/bin/bash
# Dev convenience until M7 (the real installer): build a release AI Dub Studio and put it in
# ~/Applications, so it opens from Finder/Spotlight/Launchpad without Terminal.
# The repo path is baked in (--dart-define AIDUB_ENGINE_DIR), so the app finds the engine.
#   app/tool/install_dev_app.sh
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$APP_DIR")"
NAME="AI Dub Studio.app"
DEST="$HOME/Applications"

cd "$APP_DIR"
flutter build macos --release --dart-define=AIDUB_ENGINE_DIR="$REPO"
SRC="$APP_DIR/build/macos/Build/Products/Release/$NAME"
[ -d "$SRC" ] || { echo "build output not found: $SRC" >&2; exit 1; }

# A running copy is quit first (it stops its engine cleanly); then the old copy is replaced.
if pgrep -f "$DEST/$NAME/Contents/MacOS/" >/dev/null; then
  osascript -e 'tell application id "com.aidubstudio.aidubStudio" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do pgrep -f "$DEST/$NAME/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
fi
mkdir -p "$DEST"
rm -rf "${DEST:?}/$NAME"
ditto "$SRC" "$DEST/$NAME"
echo "Installed: $DEST/$NAME  (engine: $REPO)"
echo "Open it from Finder → Applications (your home folder's), Spotlight or Launchpad."

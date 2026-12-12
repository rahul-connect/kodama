#!/bin/bash
# Kodama release build for macOS (M7b): one universal app (Apple silicon + Intel) that works without this repo,
# signed with the stable Kodama certificate when there is one (M7d, tool/signing.sh; else ad hoc), in
# build/dist/Kodama-macOS.dmg (with an Applications shortcut).
#   app/tool/build_release_mac.sh            # from anywhere; needs flutter, uv, curl, hdiutil
# The app bundles the engine's source (+ uv.lock) and uv; on first run it installs Python, the engine's packages and
# ffmpeg into ~/Library/Application Support/Kodama/runtime (lib/core/engine/runtime.dart).
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$APP_DIR")"
OUT="$APP_DIR/build/dist"
CACHE="$APP_DIR/build/uv-download"
UV_VERSION="${UV_VERSION:-$(uv --version | awk '{print $2}')}"

cd "$APP_DIR"
VERSION="$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)"
echo "Kodama $VERSION (uv $UV_VERSION)"

# 1. The Flutter app (release builds are universal: arm64 + x86_64).
flutter build macos --release
APP="$APP_DIR/build/macos/Build/Products/Release/Kodama.app"
[ -d "$APP" ] || { echo "build output not found: $APP" >&2; exit 1; }
RES="$APP/Contents/Resources"

# 2. The engine's source: the uv workspace root (pyproject.toml + uv.lock) and engine/ without tests and caches.
rm -rf "$RES/engine" && mkdir -p "$RES/engine/engine"
cp "$REPO/pyproject.toml" "$REPO/uv.lock" "$RES/engine/"
cp "$REPO/engine/pyproject.toml" "$REPO/engine/README.md" "$RES/engine/engine/"
rsync -a --exclude '__pycache__' --exclude '*.pyc' --exclude '.DS_Store' "$REPO/engine/src" "$REPO/engine/colab" "$RES/engine/engine/"
# The build stamp: a new stamp makes an installed app update its runtime on the next start.
echo "$VERSION-$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo nogit)-$(date -u +%Y%m%d%H%M%S)" > "$RES/engine/BUILD"

# 3. uv for both architectures, checksum-checked, joined into one universal binary.
mkdir -p "$CACHE" "$RES/bin"
for arch in aarch64 x86_64; do
  f="uv-$arch-apple-darwin.tar.gz"
  if [ ! -f "$CACHE/$UV_VERSION-$f" ]; then
    curl -fsSL -o "$CACHE/$UV_VERSION-$f" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$f"
    want="$(curl -fsSL "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$f.sha256" | awk '{print $1}')"
    got="$(shasum -a 256 "$CACHE/$UV_VERSION-$f" | awk '{print $1}')"
    [ "$want" = "$got" ] || { rm -f "$CACHE/$UV_VERSION-$f"; echo "uv checksum mismatch ($f)" >&2; exit 1; }
  fi
  rm -rf "${CACHE:?}/$arch" && mkdir -p "$CACHE/$arch"
  tar -xzf "$CACHE/$UV_VERSION-$f" -C "$CACHE/$arch" --strip-components 1
done
lipo -create "$CACHE/aarch64/uv" "$CACHE/x86_64/uv" -output "$RES/bin/uv"
chmod +x "$RES/bin/uv"

# 4. Signature (no Apple Developer ID yet): the stable self-signed one when available (Keychain access survives
#    updates), else ad hoc. uv first, then the whole app.
# shellcheck source=SCRIPTDIR/signing.sh
source "$APP_DIR/tool/signing.sh"
kodama_sign "$RES/bin/uv" "$APP"
codesign --verify --deep --strict "$APP"
codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => /Designated requirement: /p'
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Kodama") (app), $(lipo -archs "$RES/bin/uv") (uv)"

# 5. The disk image: Kodama.app + an Applications shortcut, in a window with a background that says "Drag Kodama to
#    Applications" and the one-line first-open hint (tool/dmg/background.tiff, drawn from background.svg). Finder lays
#    out a read-write image (window size, icon positions, background), which is then compressed. If Finder cannot be
#    scripted (no GUI session), the DMG is made without the layout and the build says so.
rm -rf "$OUT/stage" && mkdir -p "$OUT/stage/.background"
ditto "$APP" "$OUT/stage/Kodama.app"
ln -s /Applications "$OUT/stage/Applications"
cp "$APP_DIR/tool/dmg/background.tiff" "$OUT/stage/.background/background.tiff"
rm -f "$OUT/Kodama-macOS.dmg" "$OUT/rw.dmg"
hdiutil create -quiet -volname "Kodama" -srcfolder "$OUT/stage" -ov -format UDRW -fs HFS+ "$OUT/rw.dmg"
MNT="/Volumes/Kodama"
[ -d "$MNT" ] && hdiutil detach -quiet -force "$MNT" || true
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint "$MNT" "$OUT/rw.dmg"
if perl -e 'alarm 120; exec @ARGV' osascript <<'AS'  # at most 2 min (a permission prompt must not hang CI)
tell application "Finder"
  tell disk "Kodama"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 520}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Kodama.app" of container window to {165, 190}
    set position of item "Applications" of container window to {495, 190}
    update without registering applications
    delay 1
    close
  end tell
end tell
AS
then
  echo "DMG window: background + icon layout set"
else
  echo "warning: Finder could not lay out the DMG window; it has no background" >&2
fi
chflags hidden "$MNT/.background" 2>/dev/null || true
sync
hdiutil detach -quiet "$MNT" || { sleep 2; hdiutil detach -quiet -force "$MNT"; }
hdiutil convert -quiet "$OUT/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$OUT/Kodama-macOS.dmg"
rm -f "$OUT/rw.dmg"
rm -rf "$OUT/stage"
echo "Built: $OUT/Kodama-macOS.dmg ($(du -h "$OUT/Kodama-macOS.dmg" | cut -f1))"

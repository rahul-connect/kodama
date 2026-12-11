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
  rm -rf "$CACHE/$arch" && mkdir -p "$CACHE/$arch"
  tar -xzf "$CACHE/$UV_VERSION-$f" -C "$CACHE/$arch" --strip-components 1
done
lipo -create "$CACHE/aarch64/uv" "$CACHE/x86_64/uv" -output "$RES/bin/uv"
chmod +x "$RES/bin/uv"

# 4. Signature (no Apple Developer ID yet): the stable self-signed one when available (Keychain access survives
#    updates), else ad hoc. uv first, then the whole app.
source "$APP_DIR/tool/signing.sh"
kodama_sign "$RES/bin/uv" "$APP"
codesign --verify --deep --strict "$APP"
codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => /Designated requirement: /p'
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Kodama") (app), $(lipo -archs "$RES/bin/uv") (uv)"

# 5. The disk image: Kodama.app + an Applications shortcut.
rm -rf "$OUT/stage" && mkdir -p "$OUT/stage"
ditto "$APP" "$OUT/stage/Kodama.app"
ln -s /Applications "$OUT/stage/Applications"
rm -f "$OUT/Kodama-macOS.dmg"
hdiutil create -quiet -volname "Kodama" -srcfolder "$OUT/stage" -ov -format UDZO "$OUT/Kodama-macOS.dmg"
rm -rf "$OUT/stage"
echo "Built: $OUT/Kodama-macOS.dmg ($(du -h "$OUT/Kodama-macOS.dmg" | cut -f1))"

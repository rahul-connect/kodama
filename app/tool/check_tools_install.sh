#!/bin/bash
# v1.0.1: run the first-run tools install of the packaged app on a clean Mac (CI: .github/workflows/ci.yml and
# release.yml), the way a new user's Kodama does it: no Homebrew ffmpeg, the app's own uv and engine source, a fresh
# app-data folder. Then check that every pinned ffmpeg source for this Mac downloads, matches its checksum and has
# the encoders Kodama needs, so a host that starts refusing downloads (v1.0.0: HTTP 403) fails CI, not a user.
#   app/tool/check_tools_install.sh app/build/dist/Kodama-macOS.dmg
set -euo pipefail
dmg="$1"
work="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$dmg" >/dev/null
cp -R "$work/mnt/Kodama.app" "$work/Kodama.app"
hdiutil detach "$work/mnt" >/dev/null

# no ffmpeg from the runner: Homebrew's is removed and PATH is the bare system one
brew uninstall --ignore-dependencies --force ffmpeg >/dev/null 2>&1 || true
export KODAMA_HOME="$work/home" KODAMA_FFMPEG_DOWNLOAD=1
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin KODAMA_HOME="$KODAMA_HOME" KODAMA_FFMPEG_DOWNLOAD=1 \
  "$work/Kodama.app/Contents/MacOS/Kodama" --install-tools

rt="$KODAMA_HOME/runtime"
echo "ffmpeg from: $(cat "$rt/bin/ffmpeg.version")"
[[ ! -L "$rt/bin/ffmpeg" ]]  # downloaded, not linked to something on the runner
"$rt/bin/ffmpeg" -hide_banner -version | head -1
"$rt/bin/ffprobe" -hide_banner -version | head -1

# every source for this Mac, one by one (the fallback must work too)
env -i HOME="$HOME" PATH=/usr/bin:/bin "$rt/venv/bin/python" - "$work/sources" <<'PY'
import sys
from pathlib import Path
from kodama_engine import runtime_setup as r
key = r.platform_key()
for s in r.SOURCES[key]:
    r._try(s, Path(sys.argv[1]) / s.id, key, check=True)
    print(f"source {s.id}: downloaded, checksum and encoders OK")
PY
rm -rf "$work"
echo "tools install: OK"

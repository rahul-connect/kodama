#!/bin/bash
# The demo walkthrough for the README and the website: records it from the app (fake engine, invented data, drawn
# scenes) and encodes docs/media/demo.mp4 (H.264, 1280 px, silent) and docs/media/demo.gif (looping fallback).
#   app/tool/make_demo.sh            (needs ffmpeg)
set -euo pipefail
cd "$(dirname "$0")/.."
media=../docs/media
master=$(mktemp -d)/demo-master.mp4
KODAMA_DEMO="$master" flutter test integration_test/walkthrough_test.dart -d macos
ffmpeg -y -loglevel error -i "$master" -an -c:v libx264 -preset veryslow -crf 20 -tune animation \
  -pix_fmt yuv420p -movflags +faststart "$media/demo.mp4"
ffmpeg -y -loglevel error -i "$master" -filter_complex \
  "fps=12,scale=1280:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=192:stats_mode=diff[p];[b][p]paletteuse=dither=sierra2_4a:diff_mode=rectangle" \
  -loop 0 "$media/demo.gif"
rm -f "$master"
ls -la "$media/demo.mp4" "$media/demo.gif"

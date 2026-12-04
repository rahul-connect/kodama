"""Pack the macOS AppIcon PNGs (made by make_icons.swift from docs/brand) into windows/runner/resources/app_icon.ico.
   python3 app/tool/make_windows_icon.py
ICO files may hold PNG images directly (Windows Vista and later); 16 and 32 px come from the small-size design."""
import struct
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
SRC = APP / "macos/Runner/Assets.xcassets/AppIcon.appiconset"
DEST = APP / "windows/runner/resources/app_icon.ico"
SIZES = [16, 32, 64, 128, 256]

images = [(s, (SRC / f"app_icon_{s}.png").read_bytes()) for s in SIZES]
header = struct.pack("<HHH", 0, 1, len(images))
offset = len(header) + 16 * len(images)
entries, data = b"", b""
for size, png in images:
    dim = 0 if size >= 256 else size  # 0 means 256 in an ICO entry
    entries += struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(png), offset + len(data))
    data += png
DEST.parent.mkdir(parents=True, exist_ok=True)
DEST.write_bytes(header + entries + data)
print(f"{DEST.relative_to(APP)}: {', '.join(str(s) for s in SIZES)} px")

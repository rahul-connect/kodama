"""First-run setup helpers the app runs after installing the engine's Python packages (M7b).

    python -m kodama_engine.runtime_setup ffmpeg <dest-dir>

Downloads a pinned ffmpeg + ffprobe for this platform into <dest-dir>, checks the SHA-256 and prints one JSON
line per progress step ({"step": "ffmpeg", "file": ..., "done": bytes, "total": bytes}) and a final
{"ok": true} or {"ok": false, "message": ...}. Kodama downloads ffmpeg from its builders; it does not ship it.

Builds (both GPL-3.0, which allows redistribution with the source offer the builders provide):
- macOS (Apple Silicon and Intel): static builds by Martin Riedl, https://ffmpeg.martin-riedl.de (release 9.1).
- Windows (x64): "essentials" build by Gyan Doshi, https://www.gyan.dev/ffmpeg/builds/ (release 8.0).
"""
from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import stat
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

RIEDL = "https://ffmpeg.martin-riedl.de/download/macos"
GYAN = "https://github.com/GyanD/codexffmpeg/releases/download/8.0/ffmpeg-8.0-essentials_build.zip"

# platform key -> [(url, sha256, binaries inside the zip)]
FFMPEG: dict[str, list[tuple[str, str, tuple[str, ...]]]] = {
    "mac-arm64": [
        (f"{RIEDL}/arm64/1795207104_9.1/ffmpeg.zip",
         "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1", ("ffmpeg",)),
        (f"{RIEDL}/arm64/1795207104_9.1/ffprobe.zip",
         "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd", ("ffprobe",)),
    ],
    "mac-x64": [
        (f"{RIEDL}/amd64/1795212433_9.1/ffmpeg.zip",
         "35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e", ("ffmpeg",)),
        (f"{RIEDL}/amd64/1795212433_9.1/ffprobe.zip",
         "41ca7b7cba7992e33f1da3f1bf54db8ec103a4d387b1bfac3162062e8b1074ad", ("ffprobe",)),
    ],
    "win-x64": [
        (GYAN, "647e467caf82b9fa200a562769b5ff4d736aaf725804ed2c64ea9752106fa569", ("ffmpeg.exe", "ffprobe.exe")),
    ],
}
VERSION = {"mac-arm64": "9.1", "mac-x64": "9.1", "win-x64": "8.0"}


def platform_key() -> str:
    m = platform.machine().lower()
    if sys.platform == "darwin":
        return "mac-arm64" if m == "arm64" else "mac-x64"
    if sys.platform == "win32":
        return "win-x64"
    return f"{sys.platform}-{m}"


def say(**kw) -> None:
    print(json.dumps(kw), flush=True)


def _download(url: str, dest: Path, step: str) -> None:
    with urllib.request.urlopen(url, timeout=60) as r, open(dest, "wb") as f:  # noqa: S310 (fixed https URLs)
        total = int(r.headers.get("Content-Length") or 0)
        done, last = 0, -1
        while chunk := r.read(1 << 20):
            f.write(chunk)
            done += len(chunk)
            if done * 20 // max(total, 1) != last:  # about every 5 %
                last = done * 20 // max(total, 1)
                say(step=step, file=Path(url).name, done=done, total=total)


def _sha256(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    return h.hexdigest()


def install_ffmpeg(dest: Path, key: str | None = None) -> None:
    """ffmpeg + ffprobe into `dest` (skipped when the same version is already there)."""
    key = key or platform_key()
    if key not in FFMPEG:
        raise RuntimeError(f"No ffmpeg download for this system ({key}). Install ffmpeg yourself.")
    dest.mkdir(parents=True, exist_ok=True)
    marker = dest / "ffmpeg.version"
    if marker.exists() and marker.read_text().strip() == VERSION[key] and all(
            (dest / b).exists() for _, _, bins in FFMPEG[key] for b in bins):
        say(step="ffmpeg", file="ffmpeg", done=1, total=1, cached=True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        for url, sha, bins in FFMPEG[key]:
            z = Path(tmp) / Path(url).name
            _download(url, z, "ffmpeg")
            if _sha256(z) != sha:
                raise RuntimeError(f"The ffmpeg download did not match its checksum ({Path(url).name}). Try again.")
            with zipfile.ZipFile(z) as zf:
                for b in bins:
                    member = next((n for n in zf.namelist() if n.replace("\\", "/").rsplit("/", 1)[-1] == b), None)
                    if member is None:
                        raise RuntimeError(f"{b} is missing in {Path(url).name}.")
                    with zf.open(member) as src, open(dest / b, "wb") as out:
                        shutil.copyfileobj(src, out)
                    os.chmod(dest / b, os.stat(dest / b).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    marker.write_text(VERSION[key])


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2 or argv[0] != "ffmpeg":
        print("usage: python -m kodama_engine.runtime_setup ffmpeg <dest-dir>", file=sys.stderr)
        return 2
    try:
        install_ffmpeg(Path(argv[1]))
    except Exception as e:  # noqa: BLE001 (reported to the app in plain words)
        say(ok=False, message=str(e))
        return 1
    say(ok=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

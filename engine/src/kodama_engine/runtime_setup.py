"""First-run setup helpers the app runs after installing the engine's Python packages (M7b; sources v1.0.1).

    python -m kodama_engine.runtime_setup ffmpeg <dest-dir>

Puts a working ffmpeg + ffprobe into <dest-dir> and prints one JSON line per progress step
({"step": "ffmpeg", "file": ..., "done": bytes, "total": bytes}), a plain notice when a source does not work
({"step": "ffmpeg", "notice": ..., "details": ...}) and a final {"ok": true, "source": ...} or
{"ok": false, "message": ..., "details": ...}. Kodama downloads ffmpeg from its builders; it does not ship it.

In this order:
1. A working ffmpeg that is already on this computer (Homebrew, PATH): linked, nothing downloaded.
2. Pinned builds, each checked against its SHA-256 and then run once (the encoders Kodama needs must be there);
   a source that fails (refused, missing, damaged, incomplete) is skipped for the next one. Every file is tried
   3 times with a growing pause. Requests carry Kodama's own User-Agent: the macOS builder's server (Cloudflare)
   answers Python's default one with 403 Forbidden.

Builds (GPL-3.0, which allows redistribution with the source offer the builders provide):
- macOS (Apple silicon and Intel): ffmpeg-static b6.1.1 release assets on GitHub (github.com/eugeneware/ffmpeg-static),
  then the static builds by Martin Riedl (ffmpeg.martin-riedl.de, release 9.1).
- Windows (x64): the "essentials" build by Gyan Doshi on GitHub (github.com/GyanD/codexffmpeg, release 8.0), then
  ffmpeg-static b6.1.1.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import os
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from dataclasses import dataclass
from pathlib import Path

UA = "Kodama/1.0 (+https://github.com/rahul-connect/kodama)"
STATIC = "https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1"
RIEDL = "https://ffmpeg.martin-riedl.de/download/macos"
GYAN = "https://github.com/GyanD/codexffmpeg/releases/download/8.0/ffmpeg-8.0-essentials_build.zip"

# What Kodama's own ffmpeg commands need (dub audio, lossless chunks, subtitles, the evaluator's preview).
NEEDED_ENCODERS = ("aac", "flac", "libx264", "ass", "subrip", "mov_text")
TRIES = 3
PAUSE_S = 2.0  # 2 s, then 4 s


@dataclass(frozen=True)
class File:
    url: str
    sha256: str
    binary: str  # the program it holds (a .gz holds exactly that file; a .zip has it somewhere inside)


@dataclass(frozen=True)
class Source:
    id: str  # written to <dest>/ffmpeg.version
    name: str  # in plain words, for notices
    files: tuple[File, ...]


def _static(arch: str, exe: str = "") -> tuple[File, ...]:
    d = STATIC_SHA[arch]
    return (File(f"{STATIC}/ffmpeg-{arch}.gz", d[0], f"ffmpeg{exe}"),
            File(f"{STATIC}/ffprobe-{arch}.gz", d[1], f"ffprobe{exe}"))


# SHA-256 of the release assets as GitHub lists them (asset "digest").
STATIC_SHA = {
    "darwin-arm64": ("8923876afa8db5585022d7860ec7e589af192f441c56793971276d450ed3bbfa",
                     "d986a8ec7b030899fe66a8a288ed809a3543338705a3ce178cfb85869c5d80be"),
    "darwin-x64": ("929b375c1182d956c51f7ac25e0b2b0411fb01f6f407aa15c9758efeb4242106",
                   "d4da574d6e2e197bd259b47d69cf262df9e312af24ad960444f6d806d3d4c186"),
    "win32-x64": ("8883a3dffbd0a16cf4ef95206ea05283f78908dbfb118f73c83f4951dcc06d77",
                  "f309e6223ad89d2fe54bccd420a7709b66fd27540674e92309578ed491a43c8d"),
}

SOURCES: dict[str, list[Source]] = {
    "mac-arm64": [
        Source("static-6.1.1", "GitHub", _static("darwin-arm64")),
        Source("riedl-9.1", "ffmpeg.martin-riedl.de", (
            File(f"{RIEDL}/arm64/1795207104_9.1/ffmpeg.zip",
                 "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1", "ffmpeg"),
            File(f"{RIEDL}/arm64/1795207104_9.1/ffprobe.zip",
                 "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd", "ffprobe"))),
    ],
    "mac-x64": [
        Source("static-6.1.1", "GitHub", _static("darwin-x64")),
        Source("riedl-9.1", "ffmpeg.martin-riedl.de", (
            File(f"{RIEDL}/amd64/1795212433_9.1/ffmpeg.zip",
                 "35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e", "ffmpeg"),
            File(f"{RIEDL}/amd64/1795212433_9.1/ffprobe.zip",
                 "41ca7b7cba7992e33f1da3f1bf54db8ec103a4d387b1bfac3162062e8b1074ad", "ffprobe"))),
    ],
    "win-x64": [
        Source("gyan-8.0", "GitHub", (
            File(GYAN, "647e467caf82b9fa200a562769b5ff4d736aaf725804ed2c64ea9752106fa569", "ffmpeg.exe"),
            File(GYAN, "647e467caf82b9fa200a562769b5ff4d736aaf725804ed2c64ea9752106fa569", "ffprobe.exe"))),
        Source("static-6.1.1", "GitHub (second build)", _static("win32-x64", ".exe")),
    ],
}
# Installs made before v1.0.1 wrote only the version ("9.1" = Martin Riedl's build, "8.0" = Gyan's): still fine.
OLD_MARKERS = {"9.1", "8.0"}

# Places a working ffmpeg may already be (the app's own PATH has no Homebrew folder).
LOOK_IN = ("/opt/homebrew/bin", "/usr/local/bin")


class SetupError(Exception):
    """A failure in plain words (`message`) with the technical reason behind Details (`details`)."""

    def __init__(self, message: str, details: str = "") -> None:
        super().__init__(message)
        self.message, self.details = message, details


def platform_key() -> str:
    m = platform.machine().lower()
    if sys.platform == "darwin":
        return "mac-arm64" if m == "arm64" else "mac-x64"
    if sys.platform == "win32":
        return "win-x64"
    return f"{sys.platform}-{m}"


def say(**kw) -> None:
    print(json.dumps(kw), flush=True)


def _exe(key: str) -> str:
    return ".exe" if key.startswith("win") else ""


def why(e: BaseException) -> str:
    """The reason a download failed, in a few plain words."""
    if isinstance(e, urllib.error.HTTPError):
        if e.code in (401, 403, 429):
            return "the server refused"
        if e.code in (404, 410):
            return "the file is no longer there"
        return "the server had a problem"
    if isinstance(e, (urllib.error.URLError, TimeoutError, ConnectionError, OSError)):
        return "no connection to the server"
    return "something went wrong"


def fetch(url: str, dest: Path, step: str, tries: int = TRIES, pause_s: float = PAUSE_S) -> None:
    """Download `url` to `dest` with Kodama's User-Agent, `tries` times with a growing pause in between."""
    for attempt in range(1, tries + 1):
        try:
            _download(url, dest, step)
            return
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError):
            if attempt == tries:
                raise
            time.sleep(pause_s * attempt)


def _download(url: str, dest: Path, step: str) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=60) as r, open(dest, "wb") as f:  # noqa: S310 (fixed https URLs)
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


def works(ffmpeg: Path | str, ffprobe: Path | str) -> str:
    """'' when this ffmpeg + ffprobe run and have every encoder Kodama needs, else what is wrong."""
    try:
        enc = subprocess.run([str(ffmpeg), "-hide_banner", "-encoders"], capture_output=True, text=True, timeout=30)
        probe = subprocess.run([str(ffprobe), "-hide_banner", "-version"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as e:
        return f"does not run ({type(e).__name__}: {e})"
    if enc.returncode != 0 or probe.returncode != 0:
        return f"does not run (exit {enc.returncode} / {probe.returncode})"
    names = {ln.split()[1] for ln in enc.stdout.splitlines() if len(ln.split()) > 1 and len(ln.split()[0]) == 6}
    missing = [e for e in NEEDED_ENCODERS if e not in names]
    return f"has no {', '.join(missing)}" if missing else ""


def _installed(dest: Path, key: str) -> bool:
    marker = dest / "ffmpeg.version"
    if not marker.exists():
        return False
    m = marker.read_text().strip()
    known = {s.id for s in SOURCES.get(key, [])} | OLD_MARKERS
    if not (m in known or m.startswith("system:")):
        return False
    return all((dest / f"{b}{_exe(key)}").exists() for b in ("ffmpeg", "ffprobe"))  # a broken link: missing


def on_this_computer(dest: Path, key: str) -> Path | None:
    """The folder of a working ffmpeg + ffprobe already on this computer (not Kodama's own), if any."""
    x = _exe(key)
    seen: set[Path] = set()
    folders = [Path(p) for p in os.environ.get("PATH", "").split(os.pathsep) if p] + [Path(p) for p in LOOK_IN]
    for d in folders:
        try:
            d = d.resolve()
        except OSError:
            continue
        if d in seen or d == dest.resolve():
            continue
        seen.add(d)
        ff, fp = d / f"ffmpeg{x}", d / f"ffprobe{x}"
        if ff.is_file() and fp.is_file() and not works(ff, fp):
            return d
    return None


def _place(src: Path, dest: Path, name: str, link: bool) -> None:
    target = dest / name
    if target.is_symlink() or target.exists():
        target.unlink()
    if link:
        target.symlink_to(src)
    else:
        shutil.copy2(src, target)
        os.chmod(target, os.stat(target).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _unpack(archive: Path, binary: str, out: Path) -> None:
    if archive.suffix == ".gz":
        with gzip.open(archive) as src, open(out / binary, "wb") as f:
            shutil.copyfileobj(src, f)
    else:
        with zipfile.ZipFile(archive) as zf:
            member = next((n for n in zf.namelist() if n.replace("\\", "/").rsplit("/", 1)[-1] == binary), None)
            if member is None:
                raise SetupError("the download is incomplete", f"{binary} is missing in {archive.name}")
            with zf.open(member) as src, open(out / binary, "wb") as f:
                shutil.copyfileobj(src, f)
    p = out / binary
    os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    if sys.platform == "darwin":  # downloaded by a script: no quarantine flag, but clear it if a copy had one
        try:
            subprocess.run(["/usr/bin/xattr", "-d", "com.apple.quarantine", str(p)], capture_output=True)
        except OSError:
            pass


def _try(source: Source, dest: Path, key: str, check: bool) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        got: dict[str, Path] = {}
        for f in source.files:
            archive = got.get(f.url)
            if archive is None:
                archive = t / Path(f.url).name
                try:
                    fetch(f.url, archive, "ffmpeg")
                except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as e:
                    raise SetupError(why(e), f"{f.url}: {e}") from e
                if _sha256(archive) != f.sha256:
                    raise SetupError("the download was damaged", f"{archive.name}: SHA-256 does not match")
                got[f.url] = archive
            _unpack(archive, f.binary, t)
        x = _exe(key)
        if check and (bad := works(t / f"ffmpeg{x}", t / f"ffprobe{x}")):
            raise SetupError("this build is missing a video tool Kodama needs", f"ffmpeg {bad}")
        dest.mkdir(parents=True, exist_ok=True)
        for b in ("ffmpeg", "ffprobe"):
            _place(t / f"{b}{x}", dest, f"{b}{x}", link=False)
    (dest / "ffmpeg.version").write_text(source.id)


def install_ffmpeg(dest: Path, key: str | None = None, *, use_system: bool = True, check: bool = True) -> str:
    """ffmpeg + ffprobe into `dest`; returns where they came from ('cached', 'system:<folder>' or a source id)."""
    key = key or platform_key()
    sources = SOURCES.get(key)
    if not sources:
        raise SetupError(f"There is no ffmpeg download for this system ({key}). Install ffmpeg yourself.")
    if _installed(dest, key):
        say(step="ffmpeg", file="ffmpeg", done=1, total=1, cached=True)
        return "cached"
    dest.mkdir(parents=True, exist_ok=True)
    if use_system and (have := on_this_computer(dest, key)):
        x = _exe(key)
        for b in ("ffmpeg", "ffprobe"):
            _place(have / f"{b}{x}", dest, f"{b}{x}", link=not x)
        (dest / "ffmpeg.version").write_text(f"system:{have}")
        say(step="ffmpeg", file="ffmpeg", done=1, total=1, system=str(have))
        return f"system:{have}"
    reasons: list[str] = []
    for i, s in enumerate(sources):
        try:
            _try(s, dest, key, check)
            return s.id
        except SetupError as e:
            reasons.append(f"{s.name}: {e.message} ({e.details})")
            more = i + 1 < len(sources)
            say(step="ffmpeg", notice=f"Couldn't download ffmpeg ({e.message})."
                + (" Kodama will try another source." if more else ""), details=e.details)
    raise SetupError("Couldn't download ffmpeg (the video tools) from any source. Check your internet "
                     "connection, then press Try again.", "\n".join(reasons))


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2 or argv[0] != "ffmpeg":
        print("usage: python -m kodama_engine.runtime_setup ffmpeg <dest-dir>", file=sys.stderr)
        return 2
    try:
        # CI sets KODAMA_FFMPEG_DOWNLOAD=1: always the download, even where a runner has its own ffmpeg
        source = install_ffmpeg(Path(argv[1]), use_system=os.environ.get("KODAMA_FFMPEG_DOWNLOAD") != "1")
    except SetupError as e:
        say(ok=False, message=e.message, details=e.details)
        return 1
    except Exception as e:  # noqa: BLE001 (reported to the app in plain words, the reason behind Details)
        say(ok=False, message="Couldn't set up ffmpeg (the video tools). Press Try again.",
            details=f"{type(e).__name__}: {e}")
        return 1
    say(ok=True, source=source)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

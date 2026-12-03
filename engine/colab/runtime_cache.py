"""Optional Colab runtime cache on Google Drive (stdlib only; run with Colab's python3).

Off by default (RUNTIME_CACHE_MODE=off): nothing is read from or written to Drive.
  weights  model weights only (IndexTTS2 + helpers, separation, Whisper, speaker model; ~6 GB)
  full     weights + the built environments (~+5 GB)

A part is saved once as an uncompressed tar in $RUNTIME_CACHE (My Drive/anime-dub/runtime_cache/),
named <part>-<key>.tar, where the key is a hash of what went into it. Later runs restore it
instead of installing and downloading. Before saving, the size is printed, and the save is
refused when it would leave less than MIN_FREE_GB free on Drive.

  restore <part> <key> <path>...                 unpack; exit 0 = restored, 1 = not cached / broken
  save    <part> <key> [--exclude=P]... <path>... tar the paths (temp name, then rename)
  pip-before                                     remember the installed system packages
  pip-save    <part> <key>                       save only what pip installed since pip-before
  pip-restore <part> <key>                       put those files back (and drop replaced versions)
  status                                         list what is in the cache folder and its size
"""

from __future__ import annotations

import csv
import json
import os
import shutil
import site
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(os.environ.get("RUNTIME_CACHE", "") or "/nonexistent-runtime-cache")
ENABLED = bool(os.environ.get("RUNTIME_CACHE")) and os.environ.get("RUNTIME_CACHE_MODE", "off") != "off"
MIN_FREE_GB = float(os.environ.get("RUNTIME_CACHE_MIN_FREE_GB", "3"))
SNAP = Path("/content/.pip_before.json")


def _site() -> Path:
    return Path(site.getsitepackages()[0])


def _files(part: str, key: str) -> tuple[Path, Path]:
    return ROOT / f"{part}-{key}.tar", ROOT / f"{part}-{key}.json"


def _gb(n: float) -> str:
    return f"{n / 1e9:.1f} GB"


def _size(paths: list[str], exclude: list[str] = ()) -> int:
    """Bytes of the files under paths (symlinks not followed, excluded prefixes skipped)."""
    total = 0
    skip = tuple(str(Path(e)) for e in exclude)
    for p in paths:
        p = Path(p)
        if str(p).startswith(skip) or not p.exists():
            continue
        if p.is_file() or p.is_symlink():
            total += p.lstat().st_size
            continue
        for d, dirs, files in os.walk(p):
            dirs[:] = [x for x in dirs if not os.path.join(d, x).startswith(skip)]
            for f in files:
                fp = os.path.join(d, f)
                if not fp.startswith(skip):
                    try:
                        total += os.lstat(fp).st_size
                    except OSError:
                        pass
    return total


def drive_free() -> int | None:
    try:
        probe = ROOT if ROOT.exists() else ROOT.parent
        return shutil.disk_usage(probe).free
    except OSError:
        return None


def restore(part: str, key: str, paths: list[str]) -> int:
    if not ENABLED:
        return 1
    tar, man = _files(part, key)
    if not tar.exists() or not man.exists():
        print(f"[cache] {part}: not cached yet (key {key})")
        return 1
    t = time.time()
    r = subprocess.run(["tar", "-xf", str(tar), "-C", "/"], capture_output=True, text=True)
    missing = [p for p in paths if not Path(p).exists()]
    if r.returncode or missing:
        print(f"[cache] {part}: cache is broken ({r.stderr.strip()[-200:] or 'missing ' + ', '.join(missing)}); "
              "deleting it and installing normally")
        tar.unlink(missing_ok=True)
        man.unlink(missing_ok=True)
        return 1
    print(f"[cache] {part}: restored {_gb(tar.stat().st_size)} from Drive in {time.time() - t:.0f}s")
    return 0


def save(part: str, key: str, paths: list[str], extra: dict | None = None) -> int:
    if not ENABLED:
        return 0
    exclude = [a.split("=", 1)[1] for a in paths if a.startswith("--exclude=")]
    paths = [p for p in paths if not p.startswith("--exclude=") and Path(p).exists()]
    size = _size(paths, exclude)
    old = sum(f.stat().st_size for f in ROOT.glob(f"{part}-*.tar")) if ROOT.exists() else 0
    free = drive_free()
    left = None if free is None else free + old - size  # older keys of this part are deleted after saving
    print(f"[cache] {part}: {_gb(size)} to save; Drive has "
          + (f"{_gb(free)} free -> {_gb(left)} left afterwards" if free is not None else "unknown free space"))
    if left is None or left < MIN_FREE_GB * 1e9:
        print(f"[cache] {part}: NOT saved: that would leave less than {MIN_FREE_GB:.0f} GB free on Drive"
              if left is not None else f"[cache] {part}: NOT saved: could not read Drive's free space")
        return 0
    ROOT.mkdir(parents=True, exist_ok=True)
    tar, man = _files(part, key)
    rel = [str(Path(p).relative_to("/")) for p in paths]
    tmp = ROOT / f".{part}-{key}.tar.part"
    t = time.time()
    excl = [f"--exclude={str(Path(e).relative_to('/'))}" for e in exclude]
    r = subprocess.run(["tar", "-cf", str(tmp), "-C", "/", *excl, *rel], capture_output=True, text=True)
    if r.returncode:
        print(f"[cache] {part}: could not save ({r.stderr.strip()[-200:]}); next run installs normally")
        tmp.unlink(missing_ok=True)
        return 1
    tmp.rename(tar)
    man.write_text(json.dumps({"part": part, "key": key, "paths": rel, "bytes": tar.stat().st_size,
                               "created": time.strftime("%Y-%m-%d %H:%M"), **(extra or {})}, indent=1))
    for o in ROOT.glob(f"{part}-*.tar"):  # earlier keys of this part
        if o != tar:
            o.unlink(missing_ok=True)
            o.with_suffix(".json").unlink(missing_ok=True)
    print(f"[cache] {part}: saved {_gb(tar.stat().st_size)} to Drive in {time.time() - t:.0f}s")
    return 0


def _dists() -> list[str]:
    return [p.name for p in _site().glob("*.dist-info")]


def pip_before() -> int:
    SNAP.write_text(json.dumps(sorted(_dists())))
    return 0


def pip_save(part: str, key: str) -> int:
    if not ENABLED:
        return 0
    before = set(json.loads(SNAP.read_text())) if SNAP.exists() else set()
    now = set(_dists())
    added, removed = sorted(now - before), sorted(before - now)
    sp = _site()
    paths = set()
    for d in added:
        rec = sp / d / "RECORD"
        if rec.exists():
            for row in csv.reader(rec.read_text().splitlines()):
                if row and row[0]:
                    p = (sp / row[0]).resolve()
                    if p.exists():
                        paths.add(str(p))
        paths.add(str(sp / d))
    if not added:
        print(f"[cache] {part}: nothing new was installed; not saved")
        return 0
    return save(part, key, sorted(paths), {"removed_dists": removed, "added_dists": added})


def pip_restore(part: str, key: str) -> int:
    if not ENABLED:
        return 1
    tar, man = _files(part, key)
    if not man.exists():
        print(f"[cache] {part}: not cached yet (key {key})")
        return 1
    m = json.loads(man.read_text())
    for d in m.get("removed_dists", []):  # versions that pip replaced: drop their metadata
        shutil.rmtree(_site() / d, ignore_errors=True)
    return restore(part, key, [])


def status() -> int:
    """What the cache folder holds (also when the cache is off: files from earlier runs)."""
    if not ROOT.exists():
        print(f"runtime cache: {ROOT} does not exist (nothing stored on Drive)")
        return 0
    files = sorted(p for p in ROOT.iterdir() if p.is_file())
    total = sum(p.stat().st_size for p in files)
    print(f"runtime cache: {ROOT} holds {len(files)} files, {_gb(total)}")
    for p in files:
        print(f"  {p.name:48} {_gb(p.stat().st_size):>8}  {time.strftime('%Y-%m-%d %H:%M', time.localtime(p.stat().st_mtime))}")
    return 0


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    sys.exit({"restore": lambda: restore(args[0], args[1], args[2:]),
              "save": lambda: save(args[0], args[1], args[2:]),
              "pip-before": pip_before,
              "pip-save": lambda: pip_save(args[0], args[1]),
              "pip-restore": lambda: pip_restore(args[0], args[1]),
              "status": status}[cmd]())

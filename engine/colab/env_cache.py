"""Opt-in GPU environment cache (M7c; stdlib only, run with the VM's python3).

Off unless the engine sets ENV_CACHE_IN and/or ENV_CACHE_OUT (the Settings toggle "Speed up GPU setup"):
  Kaggle  ENV_CACHE_IN = /kaggle/input (an earlier run's output, attached as a kernel source),
          ENV_CACHE_OUT = /kaggle/working/envcache (this run's output)
  Colab   not yet (any folder works, e.g. a Drive folder; reaching Drive unattended needs Kodama's own Google
          sign-in, PRODUCT_SPEC §8)
The notebook's older RUNTIME_CACHE (runtime_cache.py) is separate and unchanged.

One archive, <prefix>-env-<key>.tar.zst + <prefix>-env-<key>.json, holds the ready environment: the IndexTTS2
folder with its venv (and uv's own Python when the venv uses it) and the packages setup installs into the system
Python (audio-separator, Whisper, onnxruntime-gpu). No model weights: they download in parallel with the rest
and are never the slow part (measured M7c). Caches, tests and docs are left out.
The key is a hash of everything the environment depends on (see key()); any other key, a broken archive or a
failed check after unpacking means: install normally, then build a new archive (the old one is replaced).

  key <python> <torch> <cuda> <indextts commit> <requirements hash>   print the key
  restore <key>                     unpack the matching archive; exit 0 = restored, 1 = install normally
  sys-before                        remember the system packages (before setup installs anything)
  save <key> <tts dir> [path ...]   pack and store (prints the size first; refused if Drive lacks the space)
  status                            what the cache folders hold
State for the engine: /content/env_cache_state.json {"state": restored|missing|mismatch|broken|saving|saved|
skipped|failed, "bytes", "seconds", "reason"}.
"""

from __future__ import annotations

import csv
import glob
import hashlib
import json
import os
import shutil
import site
import subprocess
import sys
import time
from pathlib import Path

FORMAT = 2  # bump when what goes into the archive changes (a new key everywhere: the next run rebuilds; 2: .kodama_ok)
IN = os.environ.get("ENV_CACHE_IN", "")
OUT = os.environ.get("ENV_CACHE_OUT", "")
PREFIX = os.environ.get("ENV_CACHE_PREFIX", "colab")
MAX_GB = float(os.environ.get("ENV_CACHE_MAX_GB", "8"))  # never store a bigger archive
MIN_FREE_GB = float(os.environ.get("ENV_CACHE_MIN_FREE_GB", "1"))  # free space that must be left afterwards
STATE = Path(os.environ.get("ENV_CACHE_STATE", "/content/env_cache_state.json"))
SNAP = Path(os.environ.get("ENV_CACHE_SNAP", "/content/.env_cache_sys_before.json"))
LOCAL = Path(os.environ.get("ENV_CACHE_LOCAL", "/content/env_cache_tmp"))
# left out of the archive: caches, tests, docs (not needed to run)
# (only names no package imports at run time: "tests", not "testing"; the stdlib's own test suite)
EXCLUDE = ["*/__pycache__", "*.pyc", "*/tests", "*/lib/python3.*/test", "*/docs", "*/.git", "*/.cache",
           "*/share/doc", "*/share/man", "*/checkpoints_2"]


def say(msg: str) -> None:
    print(f"[env cache] {msg}", flush=True)


def put_state(state: str, **kw) -> None:
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".part")
    tmp.write_text(json.dumps({"state": state, "time": time.time(), **kw}))
    tmp.replace(STATE)


def gb(n: float) -> str:
    return f"{n / 1e9:.2f} GB"


def key(python: str, torch: str, cuda: str, commit: str, reqs: str) -> str:
    raw = f"env {FORMAT} python {python} torch {torch} cuda {cuda} indextts {commit} reqs {reqs}"
    return hashlib.sha1(raw.encode()).hexdigest()[:16]


def _archives(root: str) -> list[Path]:
    if not root or not os.path.isdir(root):
        return []
    pat = os.path.join(root, "**", f"{PREFIX}-env-*.tar.zst")
    return sorted((Path(p) for p in glob.glob(pat, recursive=True)), key=lambda p: p.stat().st_mtime, reverse=True)


def _zstd() -> str | None:
    z = shutil.which("zstd")
    if z:
        return z
    # Colab and Kaggle images normally have it; otherwise a few seconds from apt
    subprocess.run("apt-get -qq install -y zstd >/dev/null 2>&1 || (apt-get -qq update && apt-get -qq install -y zstd)",
                   shell=True, capture_output=True)
    return shutil.which("zstd")


def _site() -> Path:
    return Path(site.getsitepackages()[0])


def restore(k: str) -> int:
    t = time.time()
    found = _archives(IN)
    mine = [p for p in found if p.name == f"{PREFIX}-env-{k}.tar.zst"]
    if not mine:
        if found:
            old = found[0].name.removeprefix(f"{PREFIX}-env-").removesuffix(".tar.zst")
            say(f"the stored environment is for another setup (key {old}, this VM needs {k}): installing normally, "
                "then storing a new one")
            put_state("mismatch", old_key=old, key=k)
        else:
            say("nothing stored yet: installing normally, then storing it")
            put_state("missing", key=k)
        return 1
    arc = mine[0]
    z = _zstd()
    if not z:
        say("zstd is missing: installing normally")
        put_state("broken", key=k, reason="no zstd")
        return 1
    # the CPU build of onnxruntime (if the image has one) would shadow the GPU build from the archive
    if os.path.isdir("/content"):  # only on the GPU VM, never on a computer running the tests
        subprocess.run([sys.executable, "-m", "pip", "uninstall", "-y", "-q", "onnxruntime"], capture_output=True)
    r = _sh(f"{z} -d -q -c {_q(arc)} | tar -x -C / --no-same-owner")
    if r.returncode:
        say(f"could not unpack ({r.stderr.strip()[-200:]}): installing normally, then storing a new one")
        put_state("broken", key=k, reason=r.stderr.strip()[-200:])
        return 1
    man = arc.with_name(arc.name.replace(".tar.zst", ".json"))
    try:
        m = json.loads(man.read_text())
        for d in m.get("removed_dists", []):  # system packages setup replaced: drop the old metadata
            shutil.rmtree(_site() / d, ignore_errors=True)
    except (OSError, ValueError):
        pass
    sec = round(time.time() - t)
    say(f"restored {gb(arc.stat().st_size)} in {sec}s")
    put_state("restored", key=k, bytes=arc.stat().st_size, seconds=sec)
    return 0


def _sh(cmd: str) -> subprocess.CompletedProcess:
    """A pipe whose every part must succeed (bash pipefail; /bin/sh on the VM is dash). Arguments are quoted (_q)."""
    return subprocess.run(["bash", "-o", "pipefail", "-c", cmd], capture_output=True, text=True)


def _q(p) -> str:
    return "'" + str(p).replace("'", "'\\''") + "'"


def _dists() -> list[str]:
    return sorted(p.name for p in _site().glob("*.dist-info"))


def sys_before() -> int:
    SNAP.write_text(json.dumps(_dists()))
    return 0


def _sys_files() -> tuple[list[str], list[str], list[str]]:
    """Files of the system packages installed since sys-before (from their RECORD), added and removed dists."""
    before = set(json.loads(SNAP.read_text())) if SNAP.exists() else set()
    now = set(_dists())
    added, removed = sorted(now - before), sorted(before - now)
    sp, paths = _site(), set()
    for d in added:
        rec = sp / d / "RECORD"
        if rec.exists():
            for row in csv.reader(rec.read_text().splitlines()):
                if row and row[0]:
                    p = Path(os.path.normpath(sp / row[0]))
                    if p.exists() or p.is_symlink():
                        paths.add(str(p))
        paths.add(str(sp / d))
    return sorted(paths), added, removed


def _free(root: str) -> int | None:
    """Free bytes where root is (or would be: its nearest existing parent, e.g. My Drive before the first save)."""
    p = Path(root)
    while not p.exists() and p != p.parent:
        p = p.parent
    try:
        return shutil.disk_usage(p).free
    except OSError:
        return None


def save(k: str, tts: str, extra: list[str]) -> int:
    if not OUT:
        return 0
    t = time.time()
    put_state("saving", key=k)
    z = _zstd()
    if not z:
        put_state("failed", key=k, reason="no zstd")
        say("not stored: zstd is missing")
        return 1
    sys_paths, added, removed = _sys_files()
    paths = [p for p in [tts, *extra] if os.path.exists(p)] + sys_paths
    LOCAL.mkdir(parents=True, exist_ok=True)
    lst = LOCAL / "files.txt"
    lst.write_text("\n".join(str(Path(p).relative_to("/")) for p in paths) + "\n")
    tmp = LOCAL / f"{PREFIX}-env-{k}.tar.zst"
    tmp.unlink(missing_ok=True)
    excl = " ".join(f"--exclude={_q(e)}" for e in EXCLUDE)
    # -T0: all cores; level 3 is ~as small as 9 for these files and several times faster (measured M7c)
    cmd = f"tar -c -C / {excl} --files-from={_q(lst)} | {z} -q -T0 -3 -o {_q(tmp)}"
    r = _sh(cmd)
    if r.returncode or not tmp.exists():
        put_state("failed", key=k, reason=r.stderr.strip()[-200:])
        say(f"not stored: packing failed ({r.stderr.strip()[-200:]})")
        tmp.unlink(missing_ok=True)
        return 1
    size, pack_s = tmp.stat().st_size, round(time.time() - t)
    old = sum(p.stat().st_size for p in _archives(OUT))  # replaced after the copy
    free = _free(OUT)
    say(f"archive {gb(size)} (packed in {pack_s}s); " + (f"{gb(free)} free where it goes" if free is not None else "free space unknown"))
    if size > MAX_GB * 1e9:
        put_state("skipped", key=k, bytes=size, reason=f"archive {gb(size)} is over {MAX_GB:g} GB")
        say(f"not stored: over {MAX_GB:g} GB")
        tmp.unlink(missing_ok=True)
        return 0
    if free is None or free + old - size < MIN_FREE_GB * 1e9:
        put_state("skipped", key=k, bytes=size, free=free, reason="not enough free space")
        say("not stored: not enough free space" if free is not None else "not stored: could not read the free space")
        tmp.unlink(missing_ok=True)
        return 0
    os.makedirs(OUT, exist_ok=True)
    dst = Path(OUT) / tmp.name
    part = Path(OUT) / f".{tmp.name}.part"
    t2 = time.time()
    try:
        shutil.copyfile(tmp, part)
        part.replace(dst)
    except OSError as e:
        part.unlink(missing_ok=True)
        put_state("failed", key=k, bytes=size, reason=str(e)[-200:])
        say(f"not stored: {e}")
        return 1
    finally:
        tmp.unlink(missing_ok=True)
    man = {"key": k, "format": FORMAT, "bytes": size, "created": time.strftime("%Y-%m-%d %H:%M"),
           "pack_seconds": pack_s, "copy_seconds": round(time.time() - t2), "added_dists": added,
           "removed_dists": removed, "excluded": EXCLUDE}
    dst.with_name(dst.name.replace(".tar.zst", ".json")).write_text(json.dumps(man, indent=1))
    for o in _archives(OUT):  # earlier keys: replaced
        if o != dst:
            o.unlink(missing_ok=True)
            o.with_name(o.name.replace(".tar.zst", ".json")).unlink(missing_ok=True)
    sec = round(time.time() - t)
    put_state("saved", key=k, bytes=size, seconds=sec, free=_free(OUT))
    say(f"stored {gb(size)} in {sec}s (pack {pack_s}s, copy {man['copy_seconds']}s)")
    return 0


def status() -> int:
    for root in {IN, OUT} - {""}:
        arcs = _archives(root)
        say(f"{root}: " + (", ".join(f"{a.name} {gb(a.stat().st_size)}" for a in arcs) or "empty"))
    return 0


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "key":
        print(key(*args))
        sys.exit(0)
    sys.exit({"restore": lambda: restore(args[0]),
              "sys-before": sys_before,
              "save": lambda: save(args[0], args[1], args[2:]),
              "status": status}[cmd]())

"""Self-check of what the engine needs on this computer (M7d, `GET /v1/health` · `POST /v1/repair`).

Checked on every start by the app: ffmpeg + ffprobe, the voice-activity model, the app-data and data folders.
Nothing here raises: a missing or broken part becomes a problem in plain words with what Repair does. Models
that are missing are fetched again when used (so a model deleted mid-use comes back by itself); Repair fetches
them now, after the user agreed. The Python environment itself is checked by the app (it cannot check itself).
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

from ..paths import COLAB_DIR, DATA_ROOT
from .appdata import app_dir


def _vad_path() -> Path:
    if str(COLAB_DIR) not in sys.path:
        sys.path.insert(0, str(COLAB_DIR))
    import vad  # noqa: PLC0415

    return vad.models_dir() / "silero_vad.onnx"


def _tool_ok(name: str) -> bool:
    exe = shutil.which(name)
    if not exe:
        return False
    try:
        return subprocess.run([exe, "-version"], capture_output=True, timeout=20).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def _writable(d: Path) -> bool:
    try:
        d.mkdir(parents=True, exist_ok=True)
        t = d / ".kodama_write_test"
        t.write_text("ok")
        t.unlink()
        return True
    except OSError:
        return False


def check() -> dict:
    problems: list[dict] = []
    for tool in ("ffmpeg", "ffprobe"):
        if not _tool_ok(tool):
            problems.append({"id": tool, "message": f"The video tool {tool} is missing or does not start.",
                             "action": "Press Repair: Kodama downloads its tools again.", "repair": "runtime"})
    p = _vad_path()
    if not p.exists() or p.stat().st_size < 100_000:
        problems.append({"id": "vad_model", "message": "The small speech-detection model (2 MB) is not downloaded.",
                         "action": "Press Repair to download it now (it is also downloaded by itself when needed).",
                         "repair": "engine", "minor": True})
    for name, d in (("app_data", app_dir()), ("data", DATA_ROOT)):
        if not _writable(Path(d)):
            problems.append({"id": name, "message": "Kodama cannot write to its own folder.",
                             "action": "Check that the disk is not full or read-only, then restart Kodama.",
                             "repair": None})
    return {"ok": not [x for x in problems if not x.get("minor")], "problems": problems}


def repair(items: list[str] | None = None) -> dict:
    """Fix what the engine can fix itself (models). The runtime (Python, ffmpeg) is reinstalled by the app."""
    want = set(items or ["vad_model"])
    fixed, failed = [], []
    if "vad_model" in want:
        p = _vad_path()
        try:
            if p.exists() and p.stat().st_size < 100_000:
                p.unlink()
            import vad  # noqa: PLC0415  (on sys.path through _vad_path)

            vad._session.cache_clear()
            vad._session()
            fixed.append("vad_model")
        except Exception as e:  # noqa: BLE001 - offline, disk full…
            failed.append({"id": "vad_model", "message": f"The download did not work ({type(e).__name__}).",
                           "action": "Check the internet connection, then press Repair again."})
    return {"fixed": fixed, "failed": failed, **check()}

"""M7d GPU provider "This computer": can this machine make the voices itself, and its voice tools.

Offered only when the hardware check passes:
  - Windows / Linux with an NVIDIA card of 8 GB or more graphics memory (CUDA);
  - Apple silicon with 16 GB or more memory (MPS; experimental and slow).
Everything else gets one plain sentence why not (an 8 GB M1: "This Mac has 8 GB of memory; …").

The voice tools (a Python with PyTorch, IndexTTS2 and its weights, the separator, Whisper) are downloaded only
after the user agreed (the app explains the size first), into `<app-data>/local_gpu/`, never into the engine's own
environment (no PyTorch there). State in `<app-data>/local_gpu/state.json`; `GET /v1/gpu/local` is polled while it
installs. `remove()` deletes it all (Settings, uninstall). `PROBE` and `RUN` are replaceable for tests.
"""

from __future__ import annotations

import json
import os
import platform
import shutil
import subprocess
import sys
import threading
import time
import zipfile
from pathlib import Path

from .appdata import app_dir

MIN_VRAM_GB = 8
MIN_MAC_GB = 16
TTS_ZIP = "https://codeload.github.com/index-tts/index-tts/zip/refs/heads/main"
_lock = threading.Lock()
_thread: threading.Thread | None = None


# ------------------------------------------------------------------ hardware
def _cmd(argv: list[str]) -> str:
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def probe() -> dict:
    """{"system", "machine", "memory_gb", "nvidia": [(name, vram_gb)]}."""
    system, machine = platform.system(), platform.machine().lower()
    mem = None
    if system == "Darwin":
        mem = int(_cmd(["sysctl", "-n", "hw.memsize"]).strip() or 0) / 2**30 or None
    elif hasattr(os, "sysconf") and "SC_PHYS_PAGES" in os.sysconf_names:
        mem = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30
    nv = []
    if shutil.which("nvidia-smi"):
        for line in _cmd(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"]).splitlines():
            try:
                name, vram = [x.strip() for x in line.split(",")[:2]]
                nv.append((name, round(float(vram) / 1024, 1)))
            except ValueError:
                pass
    return {"system": system, "machine": machine, "memory_gb": round(mem) if mem else None, "nvidia": nv}


PROBE = probe


def assess(hw: dict | None = None) -> dict:
    """{"ok", "kind": cuda | mps | None, "experimental", "name", "memory_gb", "reason", "speed"} in plain words."""
    hw = hw or PROBE()
    base = {"ok": False, "kind": None, "experimental": False, "name": None, "memory_gb": None, "speed": None}
    if hw["system"] == "Darwin":
        mem = hw.get("memory_gb")
        if hw["machine"] not in ("arm64", "aarch64"):
            return {**base, "memory_gb": mem,
                    "reason": "Intel Macs cannot make the voices themselves, so a cloud GPU in your own account does it."}
        if not mem or mem < MIN_MAC_GB:
            return {**base, "memory_gb": mem,
                    "reason": f"This Mac has {mem or '?'} GB of memory; making voices on a Mac needs Apple silicon "
                              f"with {MIN_MAC_GB} GB or more, so a cloud GPU in your own account does it."}
        return {**base, "ok": True, "kind": "mps", "experimental": True, "name": "Apple silicon", "memory_gb": mem,
                "reason": None, "speed": "Experimental and slow: a dub takes several times longer than on Colab."}
    cards = sorted(hw.get("nvidia") or [], key=lambda c: -c[1])
    if not cards:
        return {**base, "reason": f"No NVIDIA graphics card found (one with {MIN_VRAM_GB} GB or more can make the "
                                  "voices on this computer), so a cloud GPU in your own account does it."}
    name, vram = cards[0]
    if vram < MIN_VRAM_GB:
        return {**base, "name": name, "memory_gb": vram,
                "reason": f"Your {name} has {vram:g} GB of graphics memory; making voices needs {MIN_VRAM_GB} GB or "
                          "more, so a cloud GPU in your own account does it."}
    return {**base, "ok": True, "kind": "cuda", "name": name, "memory_gb": vram, "reason": None,
            "speed": "About as fast as a Colab GPU, with no waiting and no quota."}


# ------------------------------------------------------------------ what gets downloaded
def root() -> Path:
    return app_dir() / "local_gpu"


def items(kind: str | None) -> list[dict]:
    """What the download consists of, with sizes in GB (rounded; PyTorch for CUDA is the big one)."""
    return [
        {"id": "python", "label": "Python with PyTorch" + (" for NVIDIA" if kind == "cuda" else " for Apple silicon"),
         "gb": 4.5 if kind == "cuda" else 1.2},
        {"id": "tools", "label": "The voice tools (IndexTTS2, separator, speech recognition)", "gb": 1.5},
        {"id": "weights", "label": "The voice model (IndexTTS2)", "gb": 5.9},
        {"id": "later", "label": "Separation and speech-recognition models (on the first dub)", "gb": 2.2},
    ]


def download_gb(kind: str | None) -> float:
    return round(sum(i["gb"] for i in items(kind)), 1)


def _state_file() -> Path:
    return root() / "state.json"


def state() -> dict:
    try:
        return json.loads(_state_file().read_text())
    except (OSError, json.JSONDecodeError):
        return {"state": "not_installed"}


def _save(**kw) -> None:
    with _lock:
        root().mkdir(parents=True, exist_ok=True)
        s = {**state(), **kw}
        _state_file().write_text(json.dumps(s, indent=2) + "\n")


def python() -> Path:
    v = root() / "venv"
    return v / ("Scripts/python.exe" if os.name == "nt" else "bin/python")


def ready() -> bool:
    return state().get("state") == "ready" and python().exists()


def status(hw: dict | None = None) -> dict:
    a = assess(hw)
    s = state()
    st = s.get("state", "not_installed")
    if st == "installing" and not (_thread and _thread.is_alive()) and time.time() - s.get("ts", 0) > 120:
        st = "failed"  # the engine stopped during the download: start it again
        s.setdefault("error", "The download was interrupted. Press Download again; finished parts are kept.")
    return {**a, "state": st, "step": s.get("step"), "steps_done": s.get("steps_done", 0),
            "steps": len(STEPS), "error": s.get("error") if st == "failed" else None,
            "download_gb": download_gb(a["kind"]), "items": items(a["kind"]), "path": None}


# ------------------------------------------------------------------ install
def _uv() -> str:
    for c in (os.environ.get("KODAMA_UV"), shutil.which("uv"), str(Path.home() / ".local/bin/uv"),
              str(Path.home() / ".cargo/bin/uv")):
        if c and Path(c).exists():
            return c
    raise RuntimeError("uv is missing (Kodama's installer tool). Repair Kodama, then try again.")


def _code(dest: Path) -> None:
    if (dest / "pyproject.toml").exists():
        return
    tmp = dest.parent / "index-tts.zip"
    from kodama_engine.runtime_setup import fetch  # noqa: PLC0415 (Kodama's User-Agent, 3 tries)

    fetch(TTS_ZIP, tmp, "voice tools")
    with zipfile.ZipFile(tmp) as z:
        top = z.namelist()[0].split("/")[0]
        z.extractall(dest.parent)
    shutil.rmtree(dest, ignore_errors=True)
    (dest.parent / top).rename(dest)
    tmp.unlink(missing_ok=True)


def _steps(kind: str) -> list[tuple[str, str, object]]:
    r, uv, py = root(), _uv(), str(python())
    tts = r / "index-tts"
    torch_idx = ["--index-url", "https://download.pytorch.org/whl/cu128"] if kind == "cuda" else []
    ort = "onnxruntime-gpu" if kind == "cuda" else "onnxruntime"
    return [
        ("python", "Python", [uv, "venv", "--allow-existing", "--python", "3.12", str(r / "venv")]),
        ("torch", "PyTorch", [uv, "pip", "install", "--python", py, *torch_idx, "torch", "torchaudio"]),
        ("code", "IndexTTS2", lambda: _code(tts)),
        ("tools", "The voice tools", [uv, "pip", "install", "--python", py, "-e", str(tts), "audio-separator",
                                      "faster-whisper", ort, "huggingface_hub", "hf_xet", "soundfile", "numpy"]),
        ("weights", "The voice model", [py, "-c", "from huggingface_hub import snapshot_download as s; "
                                        f"s('IndexTeam/IndexTTS-2', local_dir={str(tts / 'checkpoints')!r}, max_workers=8)"]),
    ]


STEPS = ("python", "torch", "code", "tools", "weights")


def run(argv_or_fn, log) -> None:
    if callable(argv_or_fn):
        argv_or_fn()
        return
    p = subprocess.run(argv_or_fn, stdout=log, stderr=subprocess.STDOUT, timeout=4 * 3600)
    if p.returncode:
        raise RuntimeError(f"{Path(argv_or_fn[0]).name} stopped with an error (exit {p.returncode}).")


RUN = run


def install(hw: dict | None = None) -> dict:
    """Start the download in the background (the app asked the user first). Returns the status."""
    global _thread
    a = assess(hw)
    if not a["ok"]:
        raise ValueError(a["reason"])
    need = download_gb(a["kind"]) * 1.3 + 2
    root().mkdir(parents=True, exist_ok=True)
    free = free_gb()
    if free < need:
        raise ValueError(f"Not enough free disk space: the voice tools need about {need:.0f} GB, {free:.0f} GB is free.")
    if _thread and _thread.is_alive():
        return status(hw)
    _save(state="installing", step=None, steps_done=0, error=None, kind=a["kind"], ts=time.time())

    def work():
        log_path = root() / "install.log"
        try:
            with log_path.open("a") as log:
                for i, (sid, label, what) in enumerate(_steps(a["kind"])):
                    _save(step=label, steps_done=i, ts=time.time())
                    log.write(f"\n== {sid}\n")
                    log.flush()
                    RUN(what, log)
            _save(state="ready", step=None, steps_done=len(STEPS), installed_at=time.time(), ts=time.time())
        except Exception as e:  # noqa: BLE001 - shown in the app in plain words; details in install.log
            msg = str(e) if isinstance(e, RuntimeError) else f"{type(e).__name__}: {e}"
            _save(state="failed", error=f"The download stopped: {msg[:200]} Press Download to try again; finished "
                                        "parts are kept.", ts=time.time())

    _thread = threading.Thread(target=work, name="local-gpu-install", daemon=True)
    _thread.start()
    return status(hw)


def free_gb() -> float:
    return shutil.disk_usage(root()).free / 1e9


def remove() -> bool:
    if _thread and _thread.is_alive():
        raise ValueError("The voice tools are being downloaded; wait until it ends.")
    if not root().exists():
        return False
    shutil.rmtree(root(), ignore_errors=True)
    return True


def device() -> str:
    return state().get("kind") or assess()["kind"] or "cuda"


def worker_env() -> dict:
    """The environment the worker runs in on this computer (the venv's python, the device)."""
    tts = root() / "index-tts"
    return {**os.environ, "KODAMA_DEVICE": device(), "PYTHONPATH": str(tts), "PYTHONUNBUFFERED": "1",
            **({"PYTORCH_ENABLE_MPS_FALLBACK": "1"} if device() == "mps" else {})}


def sep_cli() -> str:
    v = root() / "venv"
    return str(v / ("Scripts/audio-separator.exe" if os.name == "nt" else "bin/audio-separator"))


def engine_python() -> str:
    return sys.executable

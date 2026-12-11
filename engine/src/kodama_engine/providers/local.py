"""M7d GPU provider "This computer" (id `local`; the old id `local_nvidia` is an alias).

Runs the GPU worker on this machine, driven by the runner exactly like a remote provider (start, poll, fetch,
release), so pause / re-attach / partial results / fallback all work the same way. The run is a separate process
(`python -m kodama_engine.local_run`, its own session), so it survives an engine restart and is re-attached by pid.
Only offered when `core.local_gpu.assess()` passes and the voice tools are downloaded.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
from pathlib import Path

from ..core import local_gpu
from ..core.events import ErrorInfo
from ..core.store import Job
from .gpu import GPUProviderError
from .remote import RemoteGPU, progress_from_log

TERMINAL = ("done", "finished", "lost")


def alive(pid: int | None) -> bool:
    if not pid:
        return False
    if os.name == "nt":
        out = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"], capture_output=True, text=True).stdout
        return str(pid) in out
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:  # a finished child of this engine stays a zombie until reaped
        return os.waitpid(pid, os.WNOHANG) == (0, 0)
    except ChildProcessError:
        return True


class LocalGPU(RemoteGPU):
    id, label = "local", "This computer"
    poll_s = 5.0
    keys_on_gpu = True  # the run inherits the engine's environment: the user's keys stay on this machine
    WORKER: list[str] | None = None  # tests: a command run as  WORKER + [job.zip, out dir]  instead of the worker

    def status(self) -> dict:
        s = local_gpu.status()
        if not s["ok"]:
            return {"id": self.id, "status": "unavailable", "message": s["reason"], "offered": False}
        if s["state"] != "ready":
            return {"id": self.id, "status": "unavailable", "offered": True,
                    "message": f"The voice tools are not downloaded yet (about {s['download_gb']:.0f} GB)."}
        return {"id": self.id, "status": "ready", "offered": True,
                "message": s["speed"] or "Voices are made on this computer."}

    def check(self) -> None:
        s = local_gpu.status()
        if not s["ok"]:
            raise GPUProviderError(ErrorInfo("gpu_unavailable", f"This computer cannot make the voices: {s['reason']}",
                                             "Choose Colab, Kaggle or Manual in Settings → Where voices are made."))
        if not local_gpu.ready():
            raise GPUProviderError(ErrorInfo(
                "gpu_unavailable", "The voice tools for this computer are not downloaded yet.",
                "Settings → Where voices are made → This computer → Download (or choose another provider)."))

    def exe(self) -> str:
        return sys.executable

    def run_dir(self, job: Job) -> Path:
        return local_gpu.root() / "runs" / job.id

    def start(self, job: Job, job_zip: Path, cache: Path | None) -> dict:
        self.check()
        run = self.run_dir(job)
        out = run / f"out{len(list(run.glob('out*'))) + 1}" if run.exists() else run / "out1"
        out.mkdir(parents=True, exist_ok=True)
        env = local_gpu.worker_env()
        if self.WORKER:
            env["KODAMA_LOCAL_WORKER"] = json.dumps(self.WORKER)
        log = run / "run.log"
        with log.open("ab") as f:
            kw: dict = {"start_new_session": True} if os.name != "nt" else \
                {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS}  # type: ignore[attr-defined]
            p = subprocess.Popen([sys.executable, "-m", "kodama_engine.local_run", str(job_zip), str(out), str(run)],
                                 stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env, cwd=run, **kw)
        return {"provider": self.id, "session": f"this computer (process {p.pid})", "pid": p.pid, "out": str(out),
                "log": str(log), "log_pos": log.stat().st_size if log.exists() else 0, "remote_state": "setup",
                "gpu": local_gpu.assess()["name"]}

    def poll(self, job: Job, h: dict) -> dict:
        h = dict(h)
        log = Path(h["log"])
        new: list[str] = []
        if log.exists():
            with log.open("rb") as f:
                f.seek(h.get("log_pos", 0))
                data = f.read()
            h["log_pos"] = h.get("log_pos", 0) + len(data)
            new = [l for l in data.decode(errors="replace").splitlines() if l.strip()]
            progress_from_log(new, h)
        h["new_log"] = new
        sf = Path(h["out"]) / "remote_state"
        if sf.exists():
            h["remote_state"] = sf.read_text().strip() or h.get("remote_state")
        rs = h.get("remote_state", "")
        if rs not in TERMINAL and not rs.startswith("failed") and not alive(h.get("pid")):
            h["remote_state"], h["lost_reason"] = "lost", "the process on this computer ended unexpectedly"
        return h

    def fetch(self, job: Job, h: dict, dest: Path) -> Path | None:
        zips = sorted(Path(h["out"]).glob("*_results*.zip"))
        if not zips:
            return None
        dest.mkdir(parents=True, exist_ok=True)
        return Path(shutil.copy2(zips[-1], dest / zips[-1].name))

    def save_cache(self, job: Job, h: dict, dest: Path) -> Path | None:
        return None  # the progress cache stays on this computer (run dir), nothing to copy

    def release(self, job: Job, h: dict) -> None:
        pid = h.get("pid")
        if not alive(pid):
            return
        try:
            if os.name == "nt":
                subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True)
            else:
                os.killpg(pid, signal.SIGTERM)
        except OSError:
            pass

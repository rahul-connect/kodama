"""Disk space the engine uses, and cleanup of what it can download or rebuild (docs/API.md /v1/storage).

Cleanable (never anything of a job that is still unfinished):
  gpu_downloads  output/remote/<job>/   results and progress caches downloaded from Colab/Kaggle
  job_packages   output/<clip>_job.zip  what was uploaded to the GPU (prepare makes it again)
  logs           <app-data>/logs/<job>.log of finished or removed jobs
  thumbnails     <app-data>/thumbs/
Shown but never deleted here: dubbed videos (the user's), the dub cache work/clips/ (line fixes and
cached voices: re-dubs need it), the user's glossary and settings.
"""

from __future__ import annotations

import shutil
from pathlib import Path

from ..paths import DATA_ROOT
from .appdata import app_dir, logs_dir
from .states import FINAL

ITEMS = {
    "gpu_downloads": ("GPU downloads", "Results and caches downloaded from the GPU for finished jobs. "
                      "Re-dubbing those jobs will take longer."),
    "job_packages": ("Job packages", "What was uploaded to the GPU. Made again when needed."),
    "logs": ("Logs", "Step logs of finished jobs."),
    "thumbnails": ("Thumbnails", "Video previews in the library."),
    "dub_cache": ("Dub cache", "Scripts, line fixes and voices per clip. Kept: re-dubs and fixes need it."),
    "dubbed_videos": ("Dubbed videos in the engine folder", "Your finished videos. Never deleted by the app."),
}


def size(p: Path) -> int:
    if p.is_file():
        return p.stat().st_size
    if not p.is_dir():
        return 0
    return sum(f.stat().st_size for f in p.rglob("*") if f.is_file() and not f.is_symlink())


def thumbs_dir() -> Path:
    d = app_dir() / "thumbs"
    d.mkdir(parents=True, exist_ok=True)
    return d


def _targets(store, data: Path) -> dict[str, list[Path]]:
    jobs = store.list()
    active_ids = {j.id for j in jobs if j.state not in FINAL}
    active_clips = {j.clip_id for j in jobs if j.state not in FINAL and j.clip_id}
    out = data / "output"
    remote = [d for d in (out / "remote").glob("*") if d.is_dir() and d.name not in active_ids]
    packages = [z for z in out.glob("*_job.zip") if z.name[: -len("_job.zip")] not in active_clips]
    logs = [f for f in logs_dir().glob("j_*.log") if f.stem not in active_ids]
    return {"gpu_downloads": remote, "job_packages": packages, "logs": logs, "thumbnails": [thumbs_dir()]}


def usage(store, data: Path | None = None) -> dict:
    data = data or DATA_ROOT
    t = _targets(store, data)
    sizes = {k: sum(size(p) for p in v) for k, v in t.items()}
    sizes["dub_cache"] = size(data / "work" / "clips")
    sizes["dubbed_videos"] = sum(size(p) for p in (data / "output").glob("*.mkv"))
    items = [{"id": k, "label": ITEMS[k][0], "note": ITEMS[k][1], "bytes": sizes[k], "can_clean": k in t}
             for k in ITEMS]
    return {"items": items, "total_bytes": sum(sizes.values()), "data_root": str(data)}


def cleanup(store, ids: list[str], data: Path | None = None) -> dict:
    """Delete the chosen cleanable items. Returns {"freed_bytes", "storage": usage(...)}."""
    data = data or DATA_ROOT
    t = _targets(store, data)
    freed = 0
    for k in ids:
        for p in t.get(k, []):
            freed += size(p)
            if k == "thumbnails":
                for f in p.glob("*"):
                    f.unlink(missing_ok=True)
            elif p.is_dir():
                shutil.rmtree(p, ignore_errors=True)
            else:
                p.unlink(missing_ok=True)
    return {"freed_bytes": freed, "storage": usage(store, data)}

"""Per-clip naming and folders, so different clips never overwrite each other.

clip_id = "<video stem>_<start as MMSS or HHMMSS>", e.g. Hajime_no_Ippo_sample_1330.
work/clips/<clip_id>/   job/, results/, clip_video.mp4, clip_subs.srt, job_meta.json,
                        overrides.json (manual fixes for THIS clip only)
output/<clip_id>_job.zip, <clip_id>_results.zip, <clip_id>_dubbed.mkv
"""

from __future__ import annotations

from pathlib import Path
from .paths import DATA_ROOT


WORK = DATA_ROOT / "work"
OUTPUT = DATA_ROOT / "output"


def clip_tag(start: float) -> str:
    s = int(round(start))
    h, m, sec = s // 3600, (s % 3600) // 60, s % 60
    return f"{h:02d}{m:02d}{sec:02d}" if h else f"{m:02d}{sec:02d}"


def clip_id(stem: str, start: float) -> str:
    return f"{stem}_{clip_tag(start)}"


def clip_dir(cid: str) -> Path:
    return WORK / "clips" / cid

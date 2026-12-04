"""Real run times, for the re-dub estimate (docs/API.md `GET /v1/jobs/{id}/redub`).

Every run that reaches `done` leaves a record in `<app-data>/timings.json`: the wall-clock seconds of each
state (preparing, waiting_gpu = GPU allocation + setup + upload, dubbing, assembling, evaluating), the GPU
provider and model, how many lines were regenerated and each regenerated line's generation seconds, and the
setup parts the worker reported. Runs from before this file existed are read from the job store's state
history (no per-line times there). Runs that paused or failed half-way are not used: their times are not
one run's times.
"""

from __future__ import annotations

import json
import re
import statistics
from pathlib import Path

from . import appdata
from .states import State as S

STAGES = (S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING)
KEEP = 200
SETUP_SINCE = 1796390000  # 2026-12-04: the faster GPU setup (M6c); older runs only count while there is no newer one


def path() -> Path:
    return appdata.app_dir() / "timings.json"


def _load() -> list[dict]:
    try:
        return json.loads(path().read_text())["runs"]
    except (OSError, ValueError, KeyError):
        return []


def segments(job, history: list[dict]) -> list[dict]:
    """The job's runs from its state history: queued → … → done, with the seconds of each state."""
    out: list[dict] = []
    cur: dict | None = None
    for a, b in zip(history, history[1:] + [None], strict=False):
        to = a.get("to_state")
        if to == S.QUEUED.value:
            note = a.get("note") or ""
            m = re.match(r"re-dub (\d+) line", note)
            cur = {"job": job.id, "start_ts": round(float(a["ts"]), 3), "provider": job.gpu_provider,
                   "kind": "redub" if note.startswith("re-dub") else "full", "lines": int(m[1]) if m else None,
                   "video_s": float(job.options.get("duration") or 0) or None, "stages": {}, "clean": True}
            continue
        if cur is None:
            continue
        if to == S.DONE.value:
            out.append(cur)
            cur = None
        elif to in (S.PAUSED.value, S.FAILED.value, S.PARTIAL.value):
            cur["clean"] = False
        elif b is not None and to in {s.value for s in STAGES}:
            cur["stages"][to] = round(cur["stages"].get(to, 0.0) + max(0.0, float(b["ts"]) - float(a["ts"])), 1)
    return out


def record(job, history: list[dict], report: dict | None, regenerated: list[int] | None) -> dict | None:
    """Save the run that just finished (called when a job reaches done)."""
    segs = segments(job, history)
    if not segs:
        return None
    r = segs[-1]
    report = report or {}
    lines = {ln["id"]: ln for ln in report.get("lines") or []}
    ids = regenerated if regenerated else [i for i, ln in lines.items() if not ln.get("skip")]
    gen = [float(lines[i]["gen_seconds"]) for i in ids
           if i in lines and isinstance(lines[i].get("gen_seconds"), (int, float)) and not lines[i].get("cached")]
    r.update(gpu=report.get("gpu"), lines=len(ids) if ids else r.get("lines"), gen_s=[round(g, 2) for g in gen],
             setup=[{"part": p.get("part"), "seconds": p.get("seconds")} for p in (report.get("setup") or {}).get("parts") or []])
    runs = [x for x in _load() if not (x.get("job") == r["job"] and x.get("start_ts") == r["start_ts"])] + [r]
    p = path()
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps({"runs": runs[-KEEP:]}, indent=1))
    tmp.replace(p)
    return r


def runs(store, provider: str | None) -> list[dict]:
    """Clean runs on this provider: saved records first, then older ones from the job store's history."""
    saved = _load()
    have = {(x.get("job"), x.get("start_ts")) for x in saved}
    out = list(saved)
    for j in store.list():
        try:
            hist = store.history(j.id)
        except Exception:  # noqa: BLE001
            continue
        out += [s for s in segments(j, hist) if (s["job"], s["start_ts"]) not in have]
    return [r for r in out if r.get("clean", True) and (provider is None or r.get("provider") == provider)]


def calibrate(store, provider: str | None, gpu: str | None = None) -> dict | None:
    """Median seconds from real runs: setup (waiting_gpu), the fixed part of a re-dub's GPU stage, per
    regenerated line, and the Mac-side states. None without any real run on this provider."""
    rs = runs(store, provider)
    if gpu:
        same = [r for r in rs if r.get("gpu") in (None, gpu)]
        rs = same or rs
    if not rs:
        return None
    med = statistics.median
    redubs = [r for r in rs if r["kind"] == "redub"]
    gens = [g for r in rs for g in r.get("gen_s") or []]
    per_line = med(gens) if gens else None

    def stage(st: S, pool: list[dict]) -> float | None:
        v = [r["stages"][st.value] for r in pool if st.value in r["stages"]]
        return med(v) if v else None

    fixed = None
    if redubs:
        f = []
        for r in redubs:
            d = r["stages"].get(S.DUBBING.value)
            if d is None:
                continue
            g = sum(r.get("gen_s") or []) or (per_line or 8.0) * (r.get("lines") or 1)
            f.append(max(30.0, d - g))
        fixed = med(f) if f else None
    pool = redubs or rs
    new_setup = [r for r in rs if float(r.get("start_ts") or 0) >= SETUP_SINCE] or rs
    return {"runs": len(rs), "redubs": len(redubs), "setup_s": stage(S.WAITING_GPU, new_setup),
            "gpu_fixed_s": fixed, "per_line_s": per_line,
            "mac": {st.value: stage(st, pool) for st in (S.PREPARING, S.ASSEMBLING, S.EVALUATING)}}

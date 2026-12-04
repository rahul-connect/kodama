"""Overall progress of a job for the app (docs/API.md `job.eta`): percent and time left.

Each stage gets an expected length; the job's place in them gives the percent:
  preparing      ~30 s + 0.5 s per second of video (subtitles, VAD, LLM script; cached re-runs are faster)
  waiting_gpu    remote GPU: allocation + setup (the pre-flight's fixed session cost, ~6-9 min on Colab)
  dubbing        the pre-flight GPU estimate minus that setup; chunk x/y when the worker reports it
  assembling     ~20 s + 0.1 s per second of video
  evaluating     ~30 s + 0.6 s per second of video (if the job evaluates)
A re-dub stores its estimate per stage in job.progress["plan"]; then those are the expected lengths.
Time inside the current stage counts up to 95 % of it, so a slow stage stalls near its end
instead of going past it. A manual GPU waits for the user: no time left is given then.
"""

from __future__ import annotations

import time

from .states import State

S = State
ORDER = [S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING]


def stage_seconds(job, gpu_total_s: float | None, setup_s: float | None) -> dict[State, float]:
    o = job.options
    video = float(o.get("duration") or o.get("video_s") or 60.0)
    gpu_total = gpu_total_s if gpu_total_s else 2.0 * video + 470
    setup = min(setup_s or 470.0, 0.8 * gpu_total)
    return {
        S.PREPARING: 30 + 0.5 * video,
        S.WAITING_GPU: setup,
        S.DUBBING: max(30.0, gpu_total - setup),
        S.ASSEMBLING: 20 + 0.1 * video,
        S.EVALUATING: (30 + 0.6 * video) if o.get("evaluate", True) else 0.0,
    }


def overall(job, history: list[dict], gpu_total_s: float | None = None, setup_s: float | None = None,
            now: float | None = None) -> dict:
    """{"percent": 0-100, "eta_s": seconds left or None, "stage": the state it counts in}."""
    now = now or time.time()
    st = job.state
    if st == S.DONE:
        return {"percent": 100, "eta_s": 0, "stage": "done"}
    if st == S.QUEUED:
        return {"percent": 0, "eta_s": None, "stage": "queued"}
    cur = job.resume_state if st == S.PAUSED and job.resume_state else st
    if cur not in ORDER:  # failed / partial: where it stopped is not known from the state alone
        last = next((S(h["from_state"]) for h in reversed(history)
                     if h.get("from_state") in {s.value for s in ORDER}), None)
        cur = last or S.PREPARING
    exp = stage_seconds(job, gpu_total_s, setup_s)
    plan = job.progress.get("plan") if isinstance(job.progress.get("plan"), dict) else None
    if plan:  # a re-dub: its own estimate, stage by stage (the time left starts at what the app showed)
        exp = {s: float(plan.get(s.value, exp[s])) for s in ORDER}
    total = sum(exp.values()) or 1.0
    before = sum(exp[s] for s in ORDER[: ORDER.index(cur)])
    entered = next((h["ts"] for h in reversed(history) if h.get("to_state") == cur.value), None)
    spent = max(0.0, now - entered) if entered else 0.0
    frac = min(0.95, spent / exp[cur]) if exp[cur] else 0.0
    chunk, chunks = job.progress.get("chunk"), job.progress.get("chunks")
    remote = job.progress.get("remote") or {}
    chunk = chunk if chunk is not None else remote.get("chunk")
    chunks = chunks or remote.get("chunks")
    if cur == S.DUBBING and chunks:
        frac = max(frac, min(1.0, (chunk or 0) / chunks))
    done_s = before + frac * exp[cur]
    pct = int(min(99, 100 * done_s / total))
    eta = None
    if st not in (S.PAUSED, S.FAILED, S.PARTIAL) and not (cur == S.WAITING_GPU and job.gpu_provider == "manual"):
        eta = round(max(0.0, total - done_s))
    return {"percent": pct, "eta_s": eta, "stage": cur.value}

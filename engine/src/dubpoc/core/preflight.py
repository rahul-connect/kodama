"""Pre-flight estimate (PRODUCT_SPEC §5.3): GPU time and LLM requests for a job, compared
with what is left in the usage meter, and how many minutes can be dubbed now.

GPU speed comes from single complete runs (complete_runs), never from timings summed over
re-runs: every report.json under work/clips/*/results/ and in output/*results*.zip, grouped by
GPU type ("Tesla T4", ...). The model:
  setup + model loads                          once per GPU session
  separation, VAD, speaker grouping            the whole video, before the first chunk
  name/stammer checks, mix, voice checks...    per second of video, chunk by chunk
  voice generation (TTS)                       per second of Japanese speech that is dubbed
Pooled over the runs found, weighted by their length; built-in T4 numbers when there are none for that GPU.
"""

from __future__ import annotations

import json
import math
import statistics
import time
import zipfile
from dataclasses import asdict, dataclass, field
from pathlib import Path

from ..paths import DATA_ROOT
from . import quota
from .usage import RESETS, Meter, llm_family

DEFAULT_GPU = "Tesla T4"
WHOLE_VIDEO = ("separation", "vad", "speakers")  # done for the whole video before chunk 1
BUILTIN = {  # Tesla T4: full 23-min episode (first, complete session: 61 min) + 80 s clip, Dec 2026
    "whole_per_s": {"separation": 0.109, "vad": 0.022, "speakers": 0.073},
    "per_s": {"rewrite": 0.208, "name_check": 0.225, "stammer_check": 0.123, "mix": 0.12, "voice_similarity": 0.18},
    "tts_per_speech_s": 3.1, "session_fixed_s": 470,
}
# M7c "Speed up GPU setup": what a stored environment saves on a session's setup until runs that used it are on
# record (then their own median is used). NOT MEASURED YET: a cautious placeholder (the venv + system packages take
# 160-280 s of a ~300 s setup, M6c; unpacking ~3 GB should take well under a minute). Replace with a Kaggle measurement.
ENV_CACHE_SAVES_S = 190
LINES_PER_MIN = 15.0  # dialogue density of past episodes, for jobs that are not prepared yet
SCRIPT_BATCH = 90  # lines per dub-script request (= adapt.CHUNK_SIZE; not imported: adapt loads the Gemini SDK)
REWRITE_BATCH = 10


@dataclass
class Speed:
    gpu: str
    source: str  # "N earlier runs" or "built-in defaults"
    whole_per_s: dict[str, float]
    per_s: dict[str, float]
    tts_per_speech_s: float
    session_fixed_s: float
    rewrite_rate: float = 0.11  # rewritten lines per dubbed line
    fixed_cached_s: float | None = None  # the same with the stored environment (M7c), from runs that used it


@dataclass
class Estimate:
    job: str
    prepared: bool
    video_s: float
    speech_s: float
    lines: int
    dubbed_lines: int
    gpu: str
    speed_source: str
    gpu_minutes: float
    gpu_minutes_cached: float | None
    gpu_hours_left: float | None
    llm_requests: int
    llm_requests_done: int
    llm_requests_left: int | None
    can_dub_minutes: float
    summary: str
    notes: list[str] = field(default_factory=list)
    # M7d: language-model limits next to the GPU quota, and when the rest continues by itself
    llm_tokens: int = 0
    llm_limits: list[dict] = field(default_factory=list)
    llm_wait_minutes: float = 0.0
    limited_by: str | None = None  # "gpu" | "llm" | None (all of it fits)
    resume_at: float | None = None  # unix time the rest continues automatically (null: nothing waits)
    parts: int = 1  # long videos go to the GPU in parts (core/parts.py)
    colab_units: float | None = None  # Colab compute units the GPU time costs (Colab only)

    def to_dict(self) -> dict:
        return asdict(self)


# ---------------------------------------------------------------- speed factors from earlier runs
def _reports(data: Path) -> list[dict]:
    out, seen = [], set()
    for p in sorted((data / "work" / "clips").glob("*/results/report.json")):
        try:
            out.append(json.loads(p.read_text()))
        except (OSError, json.JSONDecodeError):
            pass
    for z in sorted((data / "output").glob("*results*.zip")):
        try:
            with zipfile.ZipFile(z) as f:
                out.append(json.loads(f.read("results/report.json")))
        except (OSError, KeyError, zipfile.BadZipFile, json.JSONDecodeError):
            pass
    uniq = []
    for r in out:  # the same run is often both in work/ and in output/
        k = (r.get("clip_id"), json.dumps(r.get("sessions")), json.dumps(r.get("timings_s"), sort_keys=True))
        if k not in seen:
            seen.add(k)
            uniq.append(r)
    return uniq


def _gpu_of(r: dict) -> str | None:
    if r.get("gpu"):
        return r["gpu"]
    s = r.get("sessions") or []
    return s[-1].get("gpu") if s else None


AUDIO_BYTES_PER_S = 75_000  # the lossless clip audio in a job package (~4.5 MB per minute)
PART_LOAD_S = 150  # a further part on the same GPU session: the models are loaded again
LOADS = ("tts_load", "whisper_load", "separation_model_load")  # once per GPU session
BENCH = ("separation_benchmark", "tts_benchmark")  # optional extras, not part of a normal run
STAGES = ("separation", "vad", "speakers", "name_check", "stammer_check", "mix", "voice_similarity", "rewrite")


def complete_runs(r: dict) -> list[tuple[dict, float, str]]:
    """(timings, session seconds, kind) of single complete runs in one report. Timings summed
    over re-runs and resumed sessions would overstate the time a job takes, so:
      - new reports: each session has its own timings; a first session that finished the job is one run;
      - older reports with one finished session: that session;
      - older reports with several sessions: the first session was the complete fresh run, but only
        the sum of all sessions' stage timings is known, so they are scaled down to its length."""
    sessions = [s for s in r.get("sessions") or [] if s.get("minutes")]
    new = [(s["timings"], s["minutes"] * 60, "complete run") for s in sessions
           if s.get("timings") and s.get("first_session") and s.get("finished")]
    if new or any(s.get("timings") for s in sessions):
        return new
    if r.get("partial") or not sessions or not r.get("timings_s"):
        return []
    kind = "complete run" if len(sessions) == 1 else "first session (older report, stage times scaled)"
    return [(r["timings_s"], sessions[0]["minutes"] * 60, kind)]


def speed_for(gpu: str = DEFAULT_GPU, data: Path | None = None, provider: str | None = None) -> Speed:
    """`provider` given: its stored environment (M7c), if it has one, shortens the session's fixed time."""
    sp = _speed_for(gpu, data)
    if provider:
        from . import gpu_cache  # noqa: PLC0415

        c = gpu_cache.get(provider)
        if c["status"] == "on" and c.get("bytes"):
            sp.session_fixed_s = sp.fixed_cached_s if sp.fixed_cached_s else max(150.0, sp.session_fixed_s - ENV_CACHE_SAVES_S)
    return sp


def _speed_for(gpu: str = DEFAULT_GPU, data: Path | None = None) -> Speed:
    # pooled over runs, weighted by length: (stage seconds, video seconds) and (TTS seconds, speech seconds)
    whole: dict[str, list[float]] = {}
    per: dict[str, list[float]] = {}
    tts, fixed, fixed_c, rw, kinds = [0.0, 0.0], [], [], [], []
    for r in _reports(data or DATA_ROOT):
        if _gpu_of(r) != gpu or not r.get("duration"):
            continue
        clip_s = float(r["duration"])
        dub = [l for l in r.get("lines", []) if not l.get("skip")]
        speech = sum(float(l.get("target_len") or l.get("target") or 0) for l in dub)
        for t, sess_s, kind in complete_runs(r):
            gen = t.get("tts_generate", 0.0)
            leaf = sum(t.get(k, 0.0) for k in (*STAGES, *LOADS)) + gen
            work = sess_s - sum(t.get(k, 0.0) for k in BENCH)
            if leaf <= 0 or work <= 0:
                continue
            k = work / leaf  # the session's real length, spread over its stages (also covers overheads)
            for st in STAGES:
                if t.get(st):
                    acc = (whole if st in WHOLE_VIDEO else per).setdefault(st, [0.0, 0.0])
                    acc[0] += k * t[st]
                    acc[1] += clip_s
            if gen and speech:
                tts[0] += k * gen
                tts[1] += speech
            parts = (r.get("setup") or {}).get("parts") or []
            new = any("hf_xet" in str(x.get("source")) for x in parts)
            stored = any(x.get("source") == "stored environment" for x in parts)
            f = k * sum(t.get(x, 0.0) for x in LOADS) + ((r.get("setup") or {}).get("seconds") or 372)
            (fixed_c if stored else fixed).append((new, f))
            if dub:
                rw.append(len(r.get("rewrites") or []) / len(dub))
            kinds.append(kind)
    if not kinds:
        b = BUILTIN
        return Speed(gpu, f"built-in {DEFAULT_GPU} defaults (no complete earlier run on {gpu})", dict(b["whole_per_s"]),
                     dict(b["per_s"]), b["tts_per_speech_s"], b["session_fixed_s"])
    med = statistics.median
    src = f"{len(kinds)} complete earlier run(s) on {gpu}" + \
        (f"; {sum('older' in k for k in kinds)} from older reports (scaled)" if any("older" in k for k in kinds) else "")
    return Speed(gpu, src, {k: a / b for k, (a, b) in whole.items()}, {k: a / b for k, (a, b) in per.items()},
                 tts[0] / tts[1] if tts[1] else BUILTIN["tts_per_speech_s"],
                 med([f for n, f in fixed if n] or [f for _, f in fixed] or [b for _, b in fixed_c] or [BUILTIN["session_fixed_s"]]),
                 med(rw) if rw else 0.11, med([f for _, f in fixed_c]) if fixed_c else None)


# ---------------------------------------------------------------- GPU seconds for the first m seconds of video
# automatic retakes (colab_worker.retake_lines): at most RETAKE_SHARE of the dubbed lines, up to 2 more takes each;
# expected: RETAKE_EXPECTED of the lines, 1.5 takes on average (most are fixed by the first retake)
RETAKE_SHARE, RETAKE_EXPECTED, RETAKE_TAKES = 0.15, 0.10, 1.5


def retake_seconds(sp: Speed, speech_s: float) -> float:
    """Expected extra GPU time of the automatic retakes for `speech_s` seconds of dubbed speech."""
    return sp.tts_per_speech_s * speech_s * min(RETAKE_SHARE, RETAKE_EXPECTED) * RETAKE_TAKES


def gpu_seconds(sp: Speed, lines: list[dict], video_s: float, upto_s: float, only: set[int] | None = None) -> float:
    """GPU time to dub the video up to `upto_s` (lines in `only`, if given, are the only ones
    that need voice generation: the others are cached from an earlier run), automatic retakes included."""
    upto_s = min(upto_s, video_s)
    t = sp.session_fixed_s + sum(sp.whole_per_s.values()) * video_s + sum(sp.per_s.values()) * upto_s
    speech = 0.0
    for l in lines:
        if not l.get("skip") and l["start"] < upto_s and (only is None or l["id"] in only):
            speech += float(l.get("target") or l.get("duration") or 0)
    return t + sp.tts_per_speech_s * speech + retake_seconds(sp, speech)


def _llm_needed(prepared: bool, n_lines: int, rewrite_rate: float) -> int:
    return _llm_plan(prepared, n_lines, rewrite_rate)[0]


def _llm_plan(prepared: bool, n_lines: int, rewrite_rate: float) -> tuple[int, int]:
    """(requests, tokens) the job still needs from the language models (tokens estimated: quota.TOKENS)."""
    T = quota.TOKENS
    rewrites = math.ceil(rewrite_rate * n_lines / REWRITE_BATCH) if n_lines else 0
    if prepared:
        return rewrites, rewrites * T["rewrite"]  # dub script, names and speakers were already asked during prepare
    batches = max(1, math.ceil(n_lines / SCRIPT_BATCH))
    # script + word fixes (worst case), names, speakers, judge, rewrites
    tokens = batches * (T["script"] + T["fixes"]) + T["names"] + T["speakers"] + T["judge"] + rewrites * T["rewrite"]
    return 2 * batches + 1 + 1 + 1 + rewrites, tokens


def _kinds(llm_chain: list[str] | None) -> list[str]:
    """Provider kinds of the user's chain (an explicit list of model names: their families)."""
    if llm_chain is None:
        return quota.configured_kinds()
    out: list[str] = []
    for m in llm_chain:
        k = llm_family(m)
        k = "gemini" if k == "gemini-lite" else k
        if k not in out:
            out.append(k)
    return out


def estimate(job, gpu_provider: str | None = None, gpu: str | None = None, meter: Meter | None = None,
             data: Path | None = None, llm_chain: list[str] | None = None, now: float | None = None) -> Estimate:
    """`job` is a core.store.Job. Uses work/clips/<clip>/job/lines.json when prepared."""
    data = data or DATA_ROOT
    meter = meter or Meter()
    provider = gpu_provider or job.gpu_provider
    gpu = gpu or job.options.get("gpu_type") or DEFAULT_GPU
    sp = speed_for(gpu, data, provider)
    notes: list[str] = []
    lj = data / "work" / "clips" / (job.clip_id or "-") / "job" / "lines.json"
    prepared = lj.exists()
    if prepared:
        meta = json.loads(lj.read_text())
        lines = meta["lines"]
        video_s = float(meta["duration"])
        done = sum(e.get("requests", 1) for e in meta.get("llm_log", []))
        regen = {l["id"] for l in lines if l.get("regenerate")}
        has_prev = (data / "work" / "clips" / job.clip_id / "results" / "report.json").exists()
    else:
        video_s = float(job.options.get("duration") or job.options.get("video_s") or 0)
        n = round(video_s / 60 * LINES_PER_MIN)
        step = video_s / max(1, n)
        lines = [{"id": i, "start": i * step, "target": step * 0.6, "skip": False} for i in range(n)]
        done, regen, has_prev = 0, set(), False
        notes.append(f"Not prepared yet: a rough estimate ({LINES_PER_MIN:.0f} lines per minute assumed). "
                     "Run `job start` to prepare, then estimate again.")
    dubbed = [l for l in lines if not l.get("skip")]
    speech = sum(float(l.get("target") or 0) for l in dubbed)
    total = gpu_seconds(sp, lines, video_s, video_s)
    from . import parts as partsmod  # noqa: PLC0415

    n_parts = partsmod.count_for(video_s, int(video_s * AUDIO_BYTES_PER_S))
    total += (n_parts - 1) * min(sp.session_fixed_s, PART_LOAD_S)  # each further part loads the models again
    cached = gpu_seconds(sp, lines, video_s, video_s, only=regen) - sum(sp.whole_per_s.values()) * video_s \
        if has_prev else None  # separation is cached too
    left_h = meter.gpu_left_hours(provider, gpu, now)
    # how far can the GPU get with what is left this week?
    if left_h is None:
        can_s = video_s
    else:
        budget, can_s = left_h * 3600, 0.0
        if budget >= total:
            can_s = video_s
        else:
            step = 10.0
            m = step
            while m <= video_s and gpu_seconds(sp, lines, video_s, m) <= budget:
                can_s, m = m, m + step
    now_ts = time.time() if now is None else now
    caps = quota.llm_capacity(_kinds(llm_chain), meter, now_ts)
    llm_need, llm_tokens = _llm_plan(prepared, len(dubbed), sp.rewrite_rate)
    per_req = max(1, llm_tokens // max(1, llm_need)) if llm_need else quota.TOKENS["rewrite"]
    llm_left = quota.total_possible(caps, per_req) if caps else None
    limited_by, resume_at, why = None, None, ""
    if can_s < video_s and left_h is not None:
        limited_by, resume_at = "gpu", quota.gpu_reset(provider, meter, now_ts)
        why = f"the {gpus_name(provider)} GPU quota"
    if llm_left is not None and llm_left < llm_need:
        if prepared:
            notes.append(f"Language models: {llm_need} rewrite request(s) expected, {llm_left} left today: lines that "
                         "don't fit may stay unrewritten.")
        else:
            can_s, limited_by, resume_at = 0.0, "llm", quota.first_reset(caps)
            short = [c for c in caps if c["requests_left"] == 0 or c["tokens_left"] == 0] or caps
            why = f"{short[0]['label']}'s daily limit" if len(caps) == 1 else "today's language-model limits"
            notes.append(f"Language models: preparing needs about {llm_need} request(s) (~{llm_tokens // 1000}k tokens), "
                         f"{llm_left} left today. Another provider in Settings → Language models helps.")
    wait_s = quota.minute_wait_s(caps, llm_need, llm_tokens)
    if wait_s >= 60:
        notes.append(f"{caps[0]['label']}'s per-minute limit adds about {wait_s / 60:.0f} min of waiting.")
    mins, total_min = can_s / 60, video_s / 60
    at = quota.when(resume_at, now_ts) if resume_at else None
    units = round(total / 3600 * meter.units_per_hour(provider, gpu), 1) if provider == "colab" else None
    cost = f"~{total / 60:.0f} GPU min on {gpu}" + (f", about {units:g} Colab units" if units is not None else "")
    in_parts = f" in {n_parts} parts" if n_parts > 1 else ""
    if can_s >= video_s:
        summary = f"Can dub all {total_min:.0f} min now{in_parts} ({cost}"
        summary += ")" if left_h is None else f"; {meter.quota_text(provider, now)}, ~{left_h:.1f} GPU h left)"
    elif can_s <= 0:
        summary = (f"Nothing can be dubbed today: {why or 'the quota'} is used up. "
                   + (f"It starts automatically after {at}, or sooner with another provider." if at else
                      "It can start with another provider."))
    else:
        summary = (f"About {mins:.0f} of {total_min:.0f} min can be dubbed today ({cost}); the rest continues "
                   f"automatically after {at}." if at else f"About {mins:.0f} of {total_min:.0f} min can be dubbed today ({cost}).")
        notes.append(f"GPU: {total / 60:.0f} GPU min needed, {left_h * 60:.0f} left ({meter.quota_text(provider, now)}; "
                     f"resets {RESETS[meter.quota(provider)['per']]}).")
    if (rt := retake_seconds(sp, speech)) >= 30:
        notes.append(f"Includes ~{rt / 60:.0f} GPU min for automatic retakes of lines that fail a check "
                     f"(at most {RETAKE_SHARE:.0%} of the lines).")
    if cached is not None:
        notes.append(f"If the GPU cache of the last run of this clip still exists: ~{cached / 60:.0f} GPU min "
                     f"({len(regen)} line(s) regenerate).")
    return Estimate(job.id, prepared, round(video_s, 1), round(speech, 1), len(lines), len(dubbed), gpu, sp.source,
                    round(total / 60, 1), None if cached is None else round(cached / 60, 1),
                    None if left_h is None else round(left_h, 2), llm_need, done, llm_left, round(mins, 1),
                    summary, notes, llm_tokens, caps, round(wait_s / 60, 1), limited_by,
                    round(resume_at) if resume_at else None, n_parts, units)


def batch(videos: list[dict], provider: str | None = None, meter: Meter | None = None,
          now: float | None = None) -> dict:
    """`POST /v1/estimate`: the pre-flight estimate of each video before it is added, and of the whole batch."""
    from .. import source  # noqa: PLC0415
    from .runner import clip_id_for  # noqa: PLC0415
    from .store import Job  # noqa: PLC0415
    from .states import State  # noqa: PLC0415

    meter = meter or Meter()
    provider = provider or "colab"
    out, gpu_s, units, llm_need, llm_left, left_h, limited = [], 0.0, 0.0, 0, None, None, None
    any_units = False
    for v in videos:
        f = str(v.get("file") or "")
        try:
            dur = v.get("duration")
            full = float(source.probe(Path(f).expanduser())["duration_s"])
            start = v.get("start") or None
            subs = bool(v.get("subtitles_only"))
            opts = {"full": start is None, "start": start, "duration": float(dur) if start and dur else full,
                    **({"mode": "subtitles"} if subs else {})}
            j = Job(id="", file=f, state=State.QUEUED, clip_id=clip_id_for(f, opts), options=opts, gpu_provider=provider)
            e = estimate(j, gpu_provider=provider, meter=meter, now=now)
        except (OSError, ValueError, KeyError) as ex:
            out.append({"file": f, "error": {"code": "estimate_failed", "message": "This video could not be estimated.",
                                             "action": "It is estimated again when the job starts.", "details": str(ex)}})
            continue
        g = 0.0 if subs else e.gpu_minutes
        u = None if subs or e.colab_units is None else e.colab_units
        out.append({"file": f, "video_s": e.video_s, "gpu_minutes": g, "colab_units": u,
                    "llm_requests": e.llm_requests, "summary": e.summary, "limited_by": e.limited_by})
        gpu_s += g * 60
        if u is not None:
            units, any_units = units + u, True
        llm_need += e.llm_requests
        llm_left = e.llm_requests_left if e.llm_requests_left is not None else llm_left
        left_h = e.gpu_hours_left if e.gpu_hours_left is not None else left_h
        if e.limited_by == "llm":
            limited = "llm"
    # one session for the batch (Colab, this computer): its setup is paid once, not once per video
    dubs = sum(1 for v in out if "error" not in v and v["gpu_minutes"] > 0)
    shared_s = 0.0
    if provider in SHARED_SESSION and dubs > 1:
        sp = speed_for(DEFAULT_GPU, DATA_ROOT, provider)
        shared_s = (dubs - 1) * sp.session_fixed_s
        gpu_s = max(0.0, gpu_s - shared_s)
        if any_units:
            units = max(0.0, units - shared_s / 3600 * meter.units_per_hour(provider, DEFAULT_GPU))
    fits_gpu = left_h is None or gpu_s <= left_h * 3600
    fits_llm = llm_left is None or llm_need <= llm_left
    if not fits_gpu:
        limited = "gpu"
    elif not fits_llm:
        limited = "llm"
    gpu_min = round(gpu_s / 60, 1)
    parts = [f"About {gpu_min:.0f} min GPU" if gpu_min >= 1 else "Under 1 min GPU" if gpu_min > 0 else "No GPU needed"]
    if any_units:
        parts.append(f"{units:.1f} Colab units")
    parts.append("fits today's limit" if fits_gpu else "more than this week's GPU limit left: the rest waits")
    note = None
    if not fits_llm:
        caps = quota.llm_capacity(_kinds(None), meter, time.time() if now is None else now)
        at = quota.first_reset(caps) if caps else None
        when = f" until {quota.when(at, now)}" if at else ""
        note = (f"Language models: about {llm_need} requests are needed and {llm_left} are left today; "
                f"some scripts wait{when}.")
    q = meter.quota(provider) or {}
    limit = float(q["limit"]) if q.get("unit") not in (None, "hours") and q.get("limit") else None
    share = round(units / limit, 3) if limit and any_units else None
    large = any_units and (units > LARGE_UNITS or (share or 0) > LARGE_SHARE)
    return {"videos": out, "total": {"gpu_minutes": gpu_min, "colab_units": round(units, 1) if any_units else None,
                                     "gpu_hours_left": left_h, "fits": fits_gpu and fits_llm, "limited_by": limited,
                                     "text": " · ".join(parts), "llm_note": note,
                                     "units_limit": limit, "units_share": share, "large": bool(large),
                                     "setup_shared_minutes": round(shared_s / 60, 1)}}


SHARED_SESSION = {"colab", "local"}  # providers whose jobs run one after another in one session
LARGE_UNITS = 10.0  # a batch above this many compute units, or this share of the month, is "large" (the app asks)
LARGE_SHARE = 0.10


def gpus_name(provider: str | None) -> str:
    return {"colab": "Colab", "kaggle": "Kaggle", "manual": "Colab"}.get(provider or "", provider or "GPU")


def _chain() -> list[str]:
    try:
        from ..providers.llm import default  # noqa: PLC0415

        return default().chain()
    except Exception:  # noqa: BLE001
        return []

"""M5 player + review (docs/API.md): what the player needs about a dubbed video, the evaluator's
per-line flags, name pronunciations per series, and the time a re-dub of some lines would take."""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

from .. import glossary
from ..paths import DATA_ROOT
from . import preflight, timings
from .progress import stage_seconds
from .states import State as S

# --------------------------------------------------------------------- the dubbed video
def _clip(j) -> Path:
    return DATA_ROOT / "work" / "clips" / (j.clip_id or "-")


def output_file(j) -> Path | None:
    for p in (j.output, (j.progress or {}).get("previous_output"), DATA_ROOT / "output" / f"{j.clip_id}_dubbed.mkv" if j.clip_id else None):
        if p and Path(p).exists():
            return Path(p)
    return None


def _mkv_report(j) -> dict:
    res = _clip(j) / "results"
    for name in ("report_mkv.json", "report.json"):
        p = res / name
        if p.exists():
            try:
                r = json.loads(p.read_text())
            except (OSError, json.JSONDecodeError):
                continue
            if r.get("clip_id") in (None, j.clip_id):
                return r
    return {}


def media(j) -> dict | None:
    """None when the job has no video yet."""
    f = output_file(j)
    if f is None:
        return None
    r = subprocess.run(["ffprobe", "-v", "error", "-show_chapters", "-show_format",
                        "-show_entries", "stream=codec_type:stream_tags=language,title:stream_disposition=default",
                        "-of", "json", str(f)], capture_output=True, text=True, timeout=30)
    info = json.loads(r.stdout or "{}")
    rep = _mkv_report(j)
    lead = float(rep.get("mkv_lead_in") or 0.0)
    partial = bool(rep.get("partial")) or j.state == S.PARTIAL

    def tracks(kind: str) -> list[dict]:
        out = []
        for s in info.get("streams", []):
            if s.get("codec_type") != kind:
                continue
            tags = s.get("tags") or {}
            title = tags.get("title") or ""
            out.append({"index": len(out), "language": tags.get("language"), "title": title or None,
                        "default": bool((s.get("disposition") or {}).get("default")), "dub": "AI dub" in title})
        return out

    dur = float((info.get("format") or {}).get("duration") or 0) or None
    return {
        "job": j.id, "file": str(f), "duration_s": dur, "line_offset_s": round(lead, 3), "partial": partial,
        "dub_end_s": round(float(rep["dub_end"]) + lead, 3) if partial and rep.get("dub_end") is not None else None,
        "chapters": [{"title": (c.get("tags") or {}).get("title") or f"Chapter {i + 1}",
                      "start_s": round(float(c["start_time"]), 3), "end_s": round(float(c["end_time"]), 3)}
                     for i, c in enumerate(info.get("chapters", []))],
        "audio": tracks("audio"), "subtitles": tracks("subtitle"),
    }


# --------------------------------------------------------------------- evaluator flags
EVAL_FLAGS = (  # evaluate.issues() wording -> flag code
    ("timing", "timing"), ("no voice", "no_voice"), ("no Japanese voice", "no_voice"), ("WER", "wrong_words"),
    ("Japanese left", "japanese_left"), ("voice sim", "voice_mismatch"), ("inconsistent voice", "inconsistent_voice"),
    ("loudness", "loudness"), ("judge", "weak_delivery"),
)


def eval_metrics(j) -> dict[int, dict]:
    """Per-line metrics of the job's last evaluation: the clip's own (work/clips/<clip>/eval/), else the
    shared output/eval/ when it was made from this job's video."""
    mkvs = {str(p) for p in (j.output, DATA_ROOT / "output" / f"{j.clip_id}_dubbed.mkv") if p}
    for p, own in ((_clip(j) / "eval" / "metrics.json", True), (DATA_ROOT / "output" / "eval" / "metrics.json", False)):
        if not p.exists():
            continue
        try:
            m = json.loads(p.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        for v in m.values():
            if isinstance(v, dict) and (own or v.get("mkv") in mkvs):
                return {int(k): x for k, x in (v.get("lines") or {}).items()}
    return {}


def eval_flags(m: dict) -> list[str]:
    out: list[str] = []
    for text in m.get("issues") or []:
        code = next((c for prefix, c in EVAL_FLAGS if text.startswith(prefix)), None)
        if code and code not in out:
            out.append(code)
    return out


# Severity: "flags" are strong problems (shown by default), "hints" minor ones. Voice checks are judged against
# the character's own baseline in this clip: some voices always score low, so an absolute bar flags most lines.
STRONG_WER = 0.4
STRONG_TIMING_MS = 600
STRONG_LENGTH = 1.3  # got/target (too long) or target/got (too short)
VOICE_REL, VOICE_ABS = 0.6, 0.35
VOICE_CODES = {"voice_mismatch": "voice_sim", "inconsistent_voice": "consistency"}


def _median(xs: list[float]) -> float | None:
    xs = sorted(xs)
    if not xs:
        return None
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2


def baselines(src: list[dict], metrics: dict[int, dict]) -> dict[tuple[str, str], float]:
    """Median voice scores per (character, metric) in this clip."""
    vals: dict[tuple[str, str], list[float]] = {}
    for ln in src:
        ch = ln.get("character") or (metrics.get(ln["id"]) or {}).get("speaker")
        m = metrics.get(ln["id"]) or {}
        for key, v in (("voice_sim", m.get("voice_sim")), ("consistency", m.get("consistency")),
                       ("worker_sim", ln.get("voice_sim"))):
            if ch and isinstance(v, (int, float)):
                vals.setdefault((ch, key), []).append(float(v))
    return {k: med for k, v in vals.items() if (med := _median(v)) is not None}


def _low_voice(value, ch: str | None, key: str, base: dict) -> bool:
    if not isinstance(value, (int, float)):
        return False
    med = base.get((ch, key)) if ch else None
    return value < VOICE_ABS and (med is None or value < VOICE_REL * med)


def line_flags(ln: dict, m: dict, doubt: bool, base: dict) -> tuple[list[str], list[str]]:
    """(strong flags, minor hints) of one dubbed line."""
    strong: list[str] = []
    minor: list[str] = []

    def add(code: str, is_strong: bool) -> None:
        if code in strong or code in minor:
            if is_strong and code in minor:
                minor.remove(code)
                strong.append(code)
            return
        (strong if is_strong else minor).append(code)

    ch = ln.get("character") or m.get("speaker")
    if nr := ln.get("needs_rewrite"):
        long = nr.get("problem") == "too long"
        t, g = nr.get("target_s"), nr.get("got_s")
        ratio = (g / t if long else t / g) if t and g else None
        add("too_long" if long else "too_short", ratio is None or ratio >= STRONG_LENGTH)
    if doubt:
        add("wrong_voice?", False)
    if isinstance(ln.get("voice_sim"), (int, float)) and ln["voice_sim"] < 0.3:
        add("weak_voice_match", _low_voice(ln["voice_sim"], ch, "worker_sim", base))
    for code in eval_flags(m):
        if code in ("no_voice", "japanese_left"):
            add(code, True)
        elif code == "wrong_words":
            add(code, (m.get("wer") or 0) >= STRONG_WER)
        elif code == "timing":
            so, eo = m.get("start_off_ms"), m.get("end_off_ms")
            add(code, so is not None and max(abs(so), abs(eo or 0)) > STRONG_TIMING_MS)
        elif code in VOICE_CODES:
            add(code, _low_voice(m.get(VOICE_CODES[code]), ch, VOICE_CODES[code], base))
        elif code == "weak_delivery":
            j = m.get("judge") or {}
            add(code, bool(j) and min(j.get("emotion_match", 5), j.get("naturalness", 5)) <= 2)
        else:
            add(code, False)
    return strong, minor


# --------------------------------------------------------------------- series + names
def stem(j) -> str:
    meta = _clip(j) / "job_meta.json"
    if meta.exists():
        try:
            return json.loads(meta.read_text()).get("stem") or Path(j.file).stem
        except (OSError, json.JSONDecodeError):
            pass
    return Path(j.file).stem


def series(j) -> dict:
    """The job's series: the one chosen when adding the video (job option "series"), else recognised from
    the file name (glossary.series_for: known names, aliases, "Hajime no Ippo" for "... New Challenger")."""
    want = (j.options or {}).get("series")
    name = (glossary.find_series(want) or want) if want else glossary.series_for(stem(j))
    return {"id": f"s_{glossary.slug(name)}", "name": name}


def _has(word: str, text: str) -> bool:
    return bool(re.search(rf"\b{re.escape(word)}\b", text or ""))


def names(j, rows: list[dict]) -> dict:
    """The series' names that occur in this job's lines."""
    g = glossary.load(stem(j))
    out = []
    for name, e in sorted(g["names"].items()):
        ids = [r["id"] for r in rows if _has(name, r.get("dub_text") or "")]
        if ids:
            out.append({"name": name, "say": e.get("tts") or name, "set_by": "you" if e.get("status") == "user" else "auto",
                        "lines": ids})
    return {"series": series(j), "names": out}


def set_names(j, rows: list[dict], changes: list) -> None:
    """Save spellings chosen by the user (status "user": prepare's spelling vote and the GPU name checks
    leave them alone). `say: None` gives the name back to the automatic checks."""
    known = {n["name"] for n in names(j, rows)["names"]}
    st = stem(j)
    g = glossary.load(st)
    apply_name_changes(g, changes, known, "job")
    glossary.save(st, g)


def apply_name_changes(g: dict, changes: list, known: set[str], where: str = "series") -> None:
    from .service import BadRequest  # noqa: PLC0415 - service imports this module

    if not isinstance(changes, list) or not changes:
        raise BadRequest("bad_request", "Send {\"names\": [{\"name\": \"Aoki\", \"say\": \"Ah-oh-kee\"}]}.",
                         "List the names to change.")
    for c in changes:
        name = c.get("name") if isinstance(c, dict) else None
        say = c.get("say") if isinstance(c, dict) else None
        if name not in known:
            raise BadRequest("bad_name", f"\"{name}\" is not a name in this {where}.",
                             "Use the names from GET /v1/jobs/{id}/names." if where == "job" else
                             "Use the names from GET /v1/series/{id}/names.")
        if say is not None and (not isinstance(say, str) or not say.strip() or len(say) > 60 or "\n" in say):
            raise BadRequest("bad_name", f"How to say \"{name}\" must be a short spelling.", "Type it as it should sound, e.g. Ah-oh-kee.")
        e = g["names"][name]
        if say is None:
            if e.get("status") == "user":
                e.update({"tts": e.get("auto_tts") or name, "status": e.get("auto_status") or "unverified"})
                e.pop("auto_tts", None)
                e.pop("auto_status", None)
        else:
            if e.get("status") != "user":
                e["auto_tts"], e["auto_status"] = e.get("tts") or name, e.get("status") or "unverified"
            e.update({"tts": say.strip(), "status": "user", "retry": False})


def name_pending(j, report_lines: list[dict]) -> set[int]:
    """Lines whose voice text does not use the spelling the user chose for a name (re-dub pending)."""
    g = glossary.load(stem(j))
    mine = {n: e["tts"] for n, e in g["names"].items() if e.get("status") == "user"}
    out = set()
    for ln in report_lines:
        if ln.get("skip"):
            continue
        spoken = ln.get("tts_text") or ln.get("dub_text") or ""
        if any(_has(n, ln.get("dub_text") or "") and not _has(say, spoken) for n, say in mine.items()):
            out.add(ln["id"])
    return out


# --------------------------------------------------------------------- re-dub estimate
def _last_stage_seconds(history: list[dict]) -> dict[S, float]:
    """How long each Mac-side state took the last time (from the job's state history)."""
    out: dict[S, float] = {}
    for a, b in zip(history, history[1:], strict=False):
        try:
            st = S(a["to_state"])
        except ValueError:
            continue
        out[st] = max(0.0, float(b["ts"]) - float(a["ts"]))
    return out


def redub_estimate(j, line_ids: list[int], history: list[dict], store=None) -> dict:
    """What a re-dub of these lines takes. Calibrated from real runs on the job's GPU provider when there are
    any (core/timings.py: setup, the fixed part of a re-dub's GPU stage, seconds per regenerated line, Mac
    steps); otherwise from the pre-flight speeds. `stages` is the plan job.eta counts with while it runs, so
    the time left starts at exactly this estimate."""
    gpu = j.options.get("gpu_type") or preflight.DEFAULT_GPU
    sp = preflight.speed_for(gpu, DATA_ROOT, j.gpu_provider)
    lj = _clip(j) / "job" / "lines.json"
    meta = json.loads(lj.read_text()) if lj.exists() else {"lines": [], "duration": j.options.get("duration") or 60}
    video_s = float(meta.get("duration") or 60)
    chosen = [ln for ln in meta["lines"] if ln["id"] in set(line_ids) and not ln.get("skip")]
    speech = sum(float(ln.get("target") or ln.get("duration") or 0) for ln in chosen)
    share = min(1.0, speech / max(1.0, video_s))
    cal = timings.calibrate(store, j.gpu_provider, gpu) if store is not None else None
    setup = sp.session_fixed_s  # setup + model loads: once per GPU session
    gpu_s = sp.tts_per_speech_s * speech + sp.per_s.get("mix", 0.12) * video_s \
        + sum(v for k, v in sp.per_s.items() if k != "mix") * video_s * share + 20
    if cal and (cal["setup_s"] or 0) >= 1:  # under a second is no real GPU setup (a fake or an attached run)
        setup = cal["setup_s"]
    if cal and cal["gpu_fixed_s"]:
        per_line = cal["per_line_s"] or (sp.tts_per_speech_s * speech / len(chosen) if chosen else 8.0)
        gpu_s = cal["gpu_fixed_s"] + per_line * len(chosen)
    last = _last_stage_seconds(history)
    guess = stage_seconds(j, None, None)
    mac_st = {}
    for st in (S.PREPARING, S.ASSEMBLING, S.EVALUATING):
        if st == S.EVALUATING and not j.options.get("evaluate", True):
            mac_st[st.value] = 0.0
            continue
        real = (cal or {}).get("mac", {}).get(st.value)
        mac_st[st.value] = real if real is not None else min(last.get(st, guess[st]), guess[st])
    mac = sum(mac_st.values())
    total = setup + gpu_s + mac

    def mins(x: float) -> str:
        return "under 1 min" if x < 60 else f"~{round(x / 60)} min"

    n = len(line_ids)
    summary = (f"About {max(1, round(total / 60))} min: GPU setup {mins(setup)}, {n} line{'s' if n != 1 else ''} "
               f"{mins(gpu_s)}, finishing on this Mac {mins(mac)}.")
    if j.gpu_provider == "manual":
        summary += " You run the notebook yourself."
    stages = {S.PREPARING.value: round(mac_st[S.PREPARING.value], 1), S.WAITING_GPU.value: round(setup, 1),
              S.DUBBING.value: round(gpu_s, 1), S.ASSEMBLING.value: round(mac_st[S.ASSEMBLING.value], 1),
              S.EVALUATING.value: round(mac_st[S.EVALUATING.value], 1)}
    return {"job": j.id, "lines": n, "gpu_provider": j.gpu_provider, "gpu": gpu, "setup_s": round(setup),
            "gpu_s": round(gpu_s), "mac_s": round(mac), "total_s": round(total), "summary": summary,
            "stages": stages, "calibrated_from": (cal or {}).get("runs", 0)}

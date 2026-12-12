"""What both the CLI (`uv run job`) and the API server (`uv run engine serve`) do with jobs:
create, prepare a start, read and fix lines, the system scan. No printing, no HTTP here."""

from __future__ import annotations

import json
import os
import platform
import random
import re
import shutil
import subprocess
from pathlib import Path

from ..paths import DATA_ROOT
from . import review
from . import versions as lineversions
from ..providers import gpu as gpus
from . import preflight
from .runner import clip_id_for
from .states import InvalidTransition, State
from .store import Job, Store

S = State


class BadRequest(Exception):
    status = 400

    def __init__(self, code: str, message: str, action: str):
        super().__init__(message)
        self.code, self.message, self.action = code, message, action


class NotFound(BadRequest):
    status = 404


class Conflict(BadRequest):
    status = 409


class Unavailable(BadRequest):
    status = 503


def duration(file: str) -> float | None:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", file],
                       capture_output=True, text=True)
    try:
        return float(r.stdout.strip())
    except ValueError:
        return None


def create_job(store: Store, file: str, *, start: str | None = None, duration_s: float | None = None,
               keep_original: list[str] | None = None, sub_track: int | None = None, subs: str | None = None,
               gpu: str = "manual", gpu_type: str = preflight.DEFAULT_GPU, output_dir: str | None = None,
               evaluate: bool = True, tts_quality: str = "fast", gpu_fallback: list[str] | None = None,
               series: str | None = None, mode: str = "dub", audio_track: int | None = None,
               kaggle_parallel: bool = True, source_language: str | None = None, dub_anyway: bool = False) -> Job:
    p = Path(file).expanduser().resolve()
    if not p.exists():
        raise BadRequest("video_missing", f"Video not found: {p}", "Check the path; it must be a file on this computer.")
    if gpu not in gpus.PROVIDERS:
        raise BadRequest("unknown_provider", f"There is no GPU provider called {gpu!r}.",
                         f"Choose one of: {', '.join(gpus.PROVIDERS)}.")
    fb = gpu_fallback or []
    if not isinstance(fb, list) or any(f not in gpus.PROVIDERS for f in fb):
        raise BadRequest("unknown_provider", f"gpu_fallback must list GPU providers, not {fb!r}.",
                         f"Choose from: {', '.join(gpus.PROVIDERS)}.")
    if mode not in ("dub", "subtitles"):
        raise BadRequest("bad_option", f"mode must be dub or subtitles, not {mode!r}.", "Use \"dub\" or \"subtitles\".")
    if audio_track is not None and (not isinstance(audio_track, int) or isinstance(audio_track, bool) or audio_track < 0):
        raise BadRequest("bad_option", "audio_track must be a stream index.", "Use an index from POST /v1/source.")
    if mode == "subtitles":  # no GPU at all
        gpu, fb = "manual", []
    if tts_quality not in ("fast", "high"):
        raise BadRequest("bad_option", f"quality must be fast or high, not {tts_quality!r}.", "Use \"fast\" or \"high\".")
    opts: dict = {"full": not start, "keep_original": keep_original or [], "gpu_type": gpu_type, "evaluate": evaluate,
                  "tts_quality": tts_quality}
    if fb:
        opts["gpu_fallback"] = [f for f in fb if f != gpu]
    if start:
        if not duration_s:
            raise BadRequest("bad_option", "start needs duration.", "Give both start (e.g. \"13:30\") and duration in seconds.")
        opts.update(start=start, duration=float(duration_s))
    else:
        opts["duration"] = duration(str(p))
    if series is not None:
        if not isinstance(series, str) or not series.strip() or len(series) > 80 or "\n" in series:
            raise BadRequest("bad_option", "series must be a short name.", "Pick a known series or type a new name.")
        opts["series"] = " ".join(series.split())
    if mode == "subtitles":
        opts["mode"] = "subtitles"
    if not isinstance(kaggle_parallel, bool):
        raise BadRequest("bad_option", "kaggle_parallel must be true or false.", "Use true or false.")
    if not kaggle_parallel:
        opts["kaggle_parallel"] = False
    if audio_track is not None:
        opts["audio_track"] = audio_track
    if source_language is not None:
        if not (isinstance(source_language, str) and re.fullmatch(r"[a-z]{2}", source_language)):
            raise BadRequest("bad_option", "source_language must be a two-letter code.", "For example \"ja\" or \"th\".")
        opts["source_language"] = source_language
    if dub_anyway is True:
        opts["dub_anyway"] = True
    if sub_track is not None:
        opts["sub_track"] = sub_track
    if subs:
        opts["subs"] = str(Path(subs).expanduser().resolve())
    out = str(Path(output_dir).expanduser().resolve()) if output_dir else None
    return store.create(str(p), opts, out, gpu, clip_id_for(str(p), opts))


def reached_this_run(hist: list[dict]) -> set[str]:
    """The states the job's latest run reached (since it last went to queued), pauses and resumes included."""
    out: set[str] = set()
    for h in reversed(hist):
        out.add(h.get("to_state") or "")
        if h.get("to_state") == S.QUEUED.value:
            break
    return out - {S.PAUSED.value, S.FAILED.value, ""}


def ready_to_start(store: Store, j: Job, gpu: str | None = None) -> Job:
    """Move a job into a state the runner can continue from (or raise InvalidTransition)."""
    from ..providers import remote  # noqa: PLC0415

    remote_run = j.state == S.DUBBING and j.progress.get("remote") and not j.progress.get("results_zip")
    if not remote_run and not Path(j.file).is_file():
        from .runner import VIDEO_MISSING  # noqa: PLC0415

        raise BadRequest(*VIDEO_MISSING)  # nothing starts, no GPU run
    if gpu and gpu != j.gpu_provider:
        if gpu not in gpus.PROVIDERS:
            raise BadRequest("unknown_provider", f"There is no GPU provider called {gpu!r}.",
                             f"Choose one of: {', '.join(gpus.PROVIDERS)}.")
        j = store.update(j.id, gpu_provider=gpu)
    if j.state == S.FAILED:
        # Try again continues from the last finished step of this run (pauses in between count), never redoes it;
        # prepare itself reuses every cached piece (transcript, script, speakers), the GPU its finished chunks/parts
        reached = reached_this_run(store.history(j.id))
        reuse = {**j.progress, "activity": {"kind": "reusing"}}
        zp = j.progress.get("results_zip")
        if reached & {S.ASSEMBLING.value, S.EVALUATING.value} and zp and Path(zp).exists():
            return store.transition(j.id, S.ASSEMBLING, "started again from its GPU results", progress=reuse)
        prepared = DATA_ROOT / "output" / f"{j.clip_id}_job.zip" if j.clip_id else None
        if reached & {S.WAITING_GPU.value, S.DUBBING.value, S.ASSEMBLING.value} and prepared and prepared.exists() \
                and j.options.get("mode") != "subtitles":
            return store.transition(j.id, S.WAITING_GPU, "started again: already prepared", progress=reuse)
        return store.transition(j.id, S.QUEUED, "started again", progress=reuse)
    if j.state == S.PAUSED:
        return store.resume(j.id)
    if j.state == S.PARTIAL and j.gpu_provider in remote.REMOTE:
        return store.transition(j.id, S.WAITING_GPU, "continue on the remote GPU")
    if j.state == S.DUBBING and j.progress.get("remote") and not j.progress.get("results_zip"):
        return j  # re-attach
    if j.state in (S.QUEUED, S.WAITING_GPU):
        return j
    raise InvalidTransition(j.id, j.state, S.PREPARING)


# ---------------------------------------------------------------------- lines
def clip_dir(j: Job) -> Path:
    return DATA_ROOT / "work" / "clips" / (j.clip_id or "")


def _overrides_path(j: Job) -> Path:
    return clip_dir(j) / "overrides.json"


def _read_overrides(j: Job) -> dict:
    p = _overrides_path(j)
    return json.loads(p.read_text()) if p.exists() else {
        "_help": f"Manual dub fixes for clip {j.clip_id} ONLY (also written by the app: rules with \"id\")", "lines": []}


def lines(j: Job) -> dict:
    """The job's script: after a GPU run the dubbed lines (with flags), before it the prepared ones.
    Fixes saved with patch_lines but not yet dubbed are shown with "pending": true."""
    from .. import llm, llm_providers as lp  # noqa: PLC0415
    d = clip_dir(j)
    rep_p, job_p = d / "results" / "report.json", d / "job" / "lines.json"
    report = json.loads(rep_p.read_text()) if rep_p.exists() else {}
    if report.get("clip_id") not in (None, j.clip_id):
        report = {}
    job = json.loads(job_p.read_text()) if job_p.exists() else {}
    src = report.get("lines") or job.get("lines")
    if src is None:
        raise BadRequest("not_prepared", "This job has no script yet.", "Start the job: the script is made while preparing.")
    doubt = {x.get("line") for x in report.get("speaker_disagreements") or [] if "line" in x}
    pend = {r["id"]: r for r in _read_overrides(j)["lines"] if "id" in r and "match" not in r and r.get("by") == "app"}
    metrics = review.eval_metrics(j) if report else {}
    renamed = review.name_pending(j, src) if report else set()
    base = review.baselines(src, metrics) if report else {}
    versions_count = lineversions.counts(j)
    prepared = {x["id"]: x for x in job.get("lines") or []} if job.get("clip_id") in (None, j.clip_id) else {}
    out = []
    for ln in src:
        m = metrics.get(ln["id"]) or {}
        flags, hints = review.line_flags(ln, m, ln["id"] in doubt, base) if report else ([], [])
        row = {"id": ln["id"], "start": ln["start"], "end": ln["end"], "sub_text": ln["sub_text"],
               "dub_text": ln.get("dub_text", ""), "character": ln.get("character"),
               "emotion": ln.get("emotion_hint"), "skip": bool(ln.get("skip")), "flags": flags, "hints": hints,
               "warnings": ln.get("warnings") or [], "heard": m.get("heard"), "failed": bool(ln.get("failed"))}
        if row["failed"]:  # the GPU couldn't make this line: it kept the original audio (shown in Fixes)
            row["flags"] = ["not_dubbed", *[f for f in flags if f != "not_dubbed"]]
            row["warnings"] = ["Couldn't dub this line, so it keeps the original audio."]
        row["retakes"] = int(ln.get("retakes") or 0)
        row["checks"] = line_checks(ln, row) if report else []
        row["take"] = _take(ln)
        if (r := pend.get(ln["id"])) and (any(row[k] != v for k, v in _fields(r).items()) or _take(r) != row["take"]):
            changed = {k for k, v in _fields(r).items() if row[k] != v}
            row.update(_fields(r))
            row["take"] = _take(r)
            if changed - {"character"} or _take(r) != _take(ln):  # a new name alone is a label: nothing to re-dub
                row["pending"] = True
            if "character" in changed:
                row["named_by_user"] = True
        row["versions"] = versions_count.get(ln["id"], 0)
        if (p := prepared.get(ln["id"])) and p.get("script_by"):  # M7e: which grade of model wrote the script
            row["script_grade"] = lp.grade_of_label(p["script_by"])
        if ln["id"] in renamed:
            row["pending"] = True
        # prepared again since the GPU run (e.g. speakers identified anew): the next re-dub uses the new speaker
        if report and "pending" not in row and (p := prepared.get(ln["id"])) and p.get("sub_text") == ln["sub_text"] \
                and (p.get("character") or None) != (ln.get("character") or None):
            row["character"] = p.get("character")  # a label: the voice comes from the line's own audio
        row["voice_ref"] = ln.get("voice_ref") or ({"bank": "character", "own clip": "own"}.get(ln.get("spk_ref"))
                                                   if report else None)
        row["_conf"] = (p or {}).get("character_confidence") if (p := prepared.get(ln["id"])) else None
        row["_conf"] = row["_conf"] or ln.get("character_confidence")
        row["_group"] = ln.get("speaker")
        row["revoice"] = bool(report) and not row["skip"] and not row["failed"] and ln.get("spk_ref") == "bank" \
            and not ln.get("voice_ref") and not ln.get("force_bank")
        out.append(row)
    rename = _series_names(j)
    for row in out:
        row["character"] = rename(row["character"])
    voice_labels(out)
    both = overlapping(out) if report else set()
    for row in out:
        row["suggested_fix"] = None if row.get("pending") else suggest_fix(row["checks"], row, row["id"] in both)
    chars = list(dict.fromkeys(rename(s["name"]) for s in report.get("speakers") or []
                               if s.get("type", "character") == "character" and s.get("name")))
    for row in out:
        if row["character"] and row["character"] not in chars:
            chars.append(row["character"])
    used = {row["character"] for row in out if row["character"]}
    chars = [c for c in chars if c in used] + [c for c in chars if c not in used]
    from . import improve  # noqa: PLC0415

    top = lp.rank(llm.best_grade())
    for row in out:
        row["lower_grade"] = bool(row.get("script_grade")) and lp.rank(row["script_grade"]) < top \
            and not row.get("pending") and not row["skip"]
    vs = voices_info(report, out)
    return {"job": j.id, "dubbed": bool(report), "evaluated": bool(metrics), "series": review.series(j),
            "improve": improve.offer(j, out) if report else None,
            "characters": chars, "speakers": speakers_info(job, out, j), "voices": vs, "voices_note": voices_note(vs),
            "lines": out}


SURE = ("subtitles", "manual", "high", "medium", "voice library")


def voice_labels(rows: list[dict]) -> None:
    """`label`: the name to show for each line. A speaker identified with low confidence is "Voice N" (N per voice
    group of the GPU run, in order of first appearance), never a guessed name; names are labels, never the voice."""
    groups: dict[str, int] = {}
    for row in rows:
        conf, ch, grp = row.pop("_conf", None), row.get("character"), row.pop("_group", None)
        sure = row.pop("named_by_user", False) or conf in SURE or str(conf or "").startswith("auto")
        if ch and ch != "unknown" and sure:
            row["label"] = ch
        elif row["skip"] and not row.get("failed"):
            row["label"] = ch if ch and ch != "unknown" else None
        else:
            key = grp or f"line {row['id']}"
            groups.setdefault(key, len(groups) + 1)
            row["label"] = f"Voice {groups[key]}"


def revoice_lines(j) -> list[int]:
    """Lines of an existing dub whose voice came from a character's saved voice chosen by name (dubs made before
    v1.0.5): "Re-voice with original voices" re-dubs them; the GPU then keeps every line whose reference stays."""
    try:
        rows = lines(j)["lines"]
    except BadRequest:
        return []
    return [r["id"] for r in rows if r.get("revoice")]


def _series_names(j):
    """A character renamed for the series ("Announcer" → "Opponent's coach", PATCH …/voices rename) shows by its new
    name in every episode: the old name is an alias in the series' voice library (same voice, nothing re-dubbed).
    Returns name → the name to show."""
    ser = (review.series(j) or {}).get("name")
    lib = None
    if ser:
        from . import voicelib  # noqa: PLC0415

        try:
            lib = voicelib.load(ser)
        except (OSError, ValueError):
            lib = None
    if not lib or not lib.get("characters"):
        return lambda n: n
    from . import voicelib  # noqa: PLC0415

    return lambda n: (voicelib.canonical(lib, n) or n) if n else n


# ---------------------------------------------------------------------- dub quality: checks, one fix, clarity
CHECK_CODES = ("no_voice", "wrong_words", "timing", "too_long", "too_short", "japanese_left")
TEXT_CHECKS = ("shortened", "name_lost", "question_lost")
VOICE_CHECKS = ("wrong_voice?", "weak_voice_match", "voice_mismatch", "inconsistent_voice")
TIME_CHECKS = ("no_voice", "wrong_words", "length", "too_long", "too_short", "timing")
OVERLAP_S = 0.3  # two lines of different speakers overlapping this long: several people speak at once


def line_checks(ln: dict, row: dict) -> list[str]:
    """The checks a dubbed line still fails: the worker's (after its automatic retakes), the strong evaluator /
    length flags and the clarity of the dub text (docs/API.md "Dub quality")."""
    from .. import clarity  # noqa: PLC0415

    if row["skip"] and not row["failed"]:
        return []
    out = list(ln.get("checks_failed") or [])
    if row["failed"]:
        out.insert(0, "no_voice")
    out += [f for f in row["flags"] if f != "not_dubbed"]  # every strong problem (each gets a suggested fix)
    out += clarity.flags(ln.get("sub_text", ""), row.get("dub_text", ""), ln.get("names") or [])
    return list(dict.fromkeys(out))


FIXES = {"redub_more_time": "Re-dub with more time", "redub_new_text": "Re-dub with new text",
         "redub_voice": "Re-dub in {name}'s voice", "redub_take": "Re-dub with a new take", "redub_emotion": "Re-dub with stronger emotion",
         "lower_original": "Lower the original voice", "keep_original": "Keep the original"}
REASONS = {"overlap": "Several people speak at once, which can't be copied well.",
           "retakes": "Automatic retakes already tried and couldn't fix this line."}


def overlapping(rows: list[dict]) -> set[int]:
    """Lines spoken while another speaker talks (subtitle spans overlapping >= OVERLAP_S, different characters)."""
    out: set[int] = set()
    rs = sorted((r for r in rows if not r["skip"] or r.get("failed")), key=lambda r: r["start"])
    for k, a in enumerate(rs):
        for b in rs[k + 1:]:
            if b["start"] >= a["end"]:
                break
            if min(a["end"], b["end"]) - b["start"] >= OVERLAP_S and (a.get("character") or "?") != (b.get("character") or "?!"):
                out |= {a["id"], b["id"]}
    return out


def suggest_fix(checks: list[str], row: dict, overlap: bool = False) -> dict | None:
    """ONE fix the existing re-dub flow can run for each possible problem (None: no problem). "Keep the original"
    only when it is honestly best: several people speak at once, or the automatic retakes already failed."""
    if not checks:
        return None
    reason = None
    if overlap:
        kind, fields, reason = "keep_original", {"skip": True}, REASONS["overlap"]
    elif any(c in checks for c in TEXT_CHECKS):  # the words are the cause: a retake can't fix them
        kind, fields = "redub_new_text", {"dub_text": row.get("sub_text", "")}
    elif row.get("retakes") and any(c in TIME_CHECKS for c in checks):
        kind, fields, reason = "keep_original", {"skip": True}, REASONS["retakes"]
    elif any(c in checks for c in TIME_CHECKS):
        kind, fields = "redub_more_time", {"new_take": True, "more_room": True}
    elif any(c in checks for c in VOICE_CHECKS) and str(row.get("label") or "").startswith("Voice "):
        kind, fields = "redub_take", {"new_take": True}  # no sure name: never a voice chosen by a guessed name
    elif any(c in checks for c in VOICE_CHECKS):
        kind, fields = "redub_voice", {"new_take": True, "voice_bank": True}
    elif "japanese_left" in checks:
        kind, fields = "lower_original", {"lower_original": True}
    else:  # flat or wrong emotion, loudness
        kind, fields = "redub_emotion", {"new_take": True, "stronger_emotion": True}
    name = row.get("character") if row.get("character") not in (None, "", "unknown") else "the character"
    out = {"kind": kind, "label": FIXES[kind].format(name=name), "fields": fields}
    if reason:
        out["reason"] = reason
    return out


REVIEW_KEYS = {"fixes": dict, "names": dict, "marks": list, "drafts": dict, "clarity_dismissed": bool}
ENGINE_KEYS = ("running", "queued")  # kept by the engine: the fixes being re-dubbed, the next batch
REVIEW_MAX_BYTES = 2_000_000


def review_work(store, job_id: str) -> dict:
    """GET /v1/jobs/{id}/review: the saved Watch & review work, every key present."""
    d = store.review(job_id)
    return {"fixes": d.get("fixes") or {}, "names": d.get("names") or {}, "marks": d.get("marks") or [],
            "drafts": d.get("drafts") or {}, "clarity_dismissed": bool(d.get("clarity_dismissed")),
            "running": d.get("running"), "queued": d.get("queued"),
            "fixes_waiting": fixes_waiting(d), "updated_at": d.get("updated_at")}


def fixes_waiting(d: dict) -> int:
    return len(d.get("fixes") or {}) + len(d.get("names") or {})


def save_review_work(store, job_id: str, b: dict) -> dict:
    """PUT /v1/jobs/{id}/review: the keys sent replace the saved ones (the rest stay). The app owns what a fix holds;
    the engine checks only the shape. Saved at once, so nothing is lost on a quit, crash or engine restart."""
    store.get(job_id)  # 404 for an unknown job
    bad = [k for k in b if k not in REVIEW_KEYS]
    if bad:
        raise BadRequest("bad_request", f"Unknown field {bad[0]!r}.", "Send fixes, names, marks, drafts or clarity_dismissed.")
    for k, t in REVIEW_KEYS.items():
        if k in b and not isinstance(b[k], t):
            raise BadRequest("bad_request", f"\"{k}\" has the wrong type.", "See docs/API.md for the fields.")
    if "marks" in b and not all(isinstance(i, int) and not isinstance(i, bool) for i in b["marks"]):
        raise BadRequest("bad_request", "\"marks\" must list line ids.", "See docs/API.md for the fields.")
    if "drafts" in b and not all(isinstance(v, str) for v in b["drafts"].values()):
        raise BadRequest("bad_request", "\"drafts\" values must be text.", "See docs/API.md for the fields.")
    d = {**store.review(job_id), **b}
    d = {k: v for k, v in d.items() if (k in REVIEW_KEYS or k in ENGINE_KEYS) and v}  # empty ones are not kept
    if len(json.dumps(d)) > REVIEW_MAX_BYTES:
        raise BadRequest("bad_request", "Too much review work to save.", "Apply or remove some fixes first.")
    if d:
        d["updated_at"] = iso_now()
    store.put_review(job_id, d)
    return review_work(store, job_id)


def applied_review_work(store, job_id: str, line_ids: list[int] | None = None) -> None:
    """A re-dub applied the fixes: they move to "running" (shown as "Re-dubbing…" with their own labels, locked)
    until the re-dub ends (`Engine.next_batch`); marks and the dismissed offer stay."""
    d = store.review(job_id)
    keep = {k: d[k] for k in ("marks", "clarity_dismissed") if d.get(k)}
    run = {"fixes": d.get("fixes") or {}, "names": d.get("names") or {}, "line_ids": sorted(line_ids or [])}
    if run["fixes"] or run["names"] or run["line_ids"]:
        keep["running"] = run
    store.put_review(job_id, {**keep, "updated_at": iso_now()} if keep else {})


def queue_review_work(store, job_id: str, line_ids: list[int]) -> dict:
    """"Apply when this finishes": the saved fixes (still editable) start by themselves after the running re-dub."""
    d = store.review(job_id)
    old = (d.get("queued") or {}).get("line_ids") or []
    d["queued"] = {"line_ids": sorted({*old, *line_ids}), "at": iso_now()}
    store.put_review(job_id, d)
    return d["queued"]


def iso_now() -> str:
    from datetime import datetime, timezone  # noqa: PLC0415
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def clarity_check(j: Job, line_ids: list[int] | None = None) -> dict:
    """POST /v1/jobs/{id}/clarity: the clarity check on the job's script and proposed rewrites of the flagged lines
    in ONE batched request (none when nothing is flagged). No GPU; nothing saved."""
    from .. import clarity, glossary, llm  # noqa: PLC0415

    rows = {r["id"]: r for r in lines(j)["lines"]}
    jp = clip_dir(j) / "job" / "lines.json"
    prepared = {x["id"]: x for x in (json.loads(jp.read_text()).get("lines") or [])} if jp.exists() else {}
    script = [{**prepared.get(i, {}), "id": i, "sub_text": r["sub_text"], "dub_text": r["dub_text"], "skip": r["skip"],
               "start": r["start"], "end": r["end"], "duration": r["end"] - r["start"]} for i, r in rows.items()]
    script.sort(key=lambda l: l["start"])
    try:
        g = glossary.load(Path(j.video).stem)
        known, style = list(g.get("names") or []), g.get("style")
    except Exception:  # noqa: BLE001 - names only sharpen the check
        known, style = [], None
    bad = clarity.flagged(script, known)
    if line_ids is not None:
        bad = {i: f for i, f in bad.items() if i in set(line_ids)}
    avail = clarity.available(script)
    out = {"checked": sum(not l["skip"] for l in script), "requests": 0, "model": None, "lines": []}
    got: dict[int, str] = {}
    if bad:
        try:
            got, out["model"] = clarity.rewrite(script, sorted(bad), known, style)
            out["requests"] = 1
        except llm.BestUnavailable as e:
            out["best_unavailable"] = e.info
        except RuntimeError as e:
            raise Unavailable("llm_unavailable", f"No language model answered ({str(e)[:160]}).",
                              "Check the language models in Settings, or try again in a minute.") from None
    for i in sorted(bad, key=lambda i: rows[i]["start"]):
        out["lines"].append({"id": i, "sub_text": rows[i]["sub_text"], "dub_text": rows[i]["dub_text"], "problems": bad[i],
                             "available_s": avail[i]["available"], "proposal": got.get(i)})
    return out


def prepared_speakers(j: Job) -> dict | None:
    """The `speakers` check prepare wrote into the clip's job/lines.json (None before preparing)."""
    p = clip_dir(j) / "job" / "lines.json"
    try:
        return json.loads(p.read_text()).get("speakers")
    except (OSError, json.JSONDecodeError, BadRequest):
        return None


def speaker_changes(j: Job) -> list[int]:
    """Lines whose speaker (so whose voice) differs from the last GPU run: they are pending in GET /lines."""
    try:
        rows = lines(j)["lines"]
    except BadRequest:
        return []
    d = clip_dir(j)
    rep = json.loads((d / "results" / "report.json").read_text()) if (d / "results" / "report.json").exists() else {}
    old = {x["id"]: x.get("character") for x in rep.get("lines") or []}
    return [r["id"] for r in rows if r.get("pending") and r["id"] in old and old[r["id"]] != r["character"]
            and not r["skip"]]


def speakers_info(job: dict, rows: list[dict], j: Job | None = None) -> dict:
    """Where the speaker names come from and a warning when they could not be identified (docs/API.md)."""
    sp = job.get("speakers")
    if not sp:  # prepared before speaker checks existed: judge from the lines themselves
        from .. import characters  # noqa: PLC0415

        sp = characters.check([{"character": r["character"], "skip": r["skip"]} for r in rows],
                              "" if job.get("character_trust", True) else "failed")
    named = (j.progress.get("speakers_named") if j else None) or None
    from .. import characters  # noqa: PLC0415

    at = None
    if j is not None:
        try:
            at = (clip_dir(j) / "job" / "lines.json").stat().st_mtime
        except (OSError, BadRequest):
            at = None
    return {"source": sp.get("source"), "model": sp.get("model"), "unknown": sp.get("unknown", 0),
            "from_subtitles": sp.get("from_subtitles", 0), "warning": characters.friendly(sp.get("warning"), at),
            "named_again": {"at": named["at"], "changed": [i for i in named.get("changed") or []
                                                           if any(r["id"] == i and r.get("pending") for r in rows)]}
            if named and named.get("ok") else None}


def voices_info(report: dict, rows: list[dict]) -> list[dict]:
    """Each character's voice reference from the GPU run: the lines it was made of, or why there is none."""
    used = {r["character"] for r in rows if r["character"] and not r["skip"]}
    out = []
    for s in report.get("speakers") or []:
        if s.get("type", "character") != "character" or s.get("name") not in used:
            continue
        b = s.get("bank")
        out.append({"character": s["name"], "lines": len(s.get("lines") or []),
                    "reference": {"lines": b.get("lines") or [], "seconds": b.get("seconds"), "snr_db": b.get("snr_db"),
                                  "source": b.get("source") if b.get("source") in ("library", "borrowed") else "clip"}
                    if b else None,
                    "warning": None if b else _voice_words(s.get("warning") or s.get("note"))})
        if b and b.get("source") == "borrowed":  # too little speech of its own: a matching voice (voices_note)
            out[-1]["borrowed"] = _borrowed(b)
    return out


def _borrowed(b: dict) -> dict:
    f = b.get("borrowed_from") or ""
    kind, _, name = f.partition(":")
    return {"from": kind or "builtin", "name": name or None,
            "label": f"{name}'s voice from this series" if kind == "library" else "a built-in voice"}


def voices_note(voices: list[dict]) -> dict | None:
    """One grey line for the characters that got a matching voice (too little speech of their own to copy)."""
    got = [v["character"] for v in voices if v.get("borrowed")]
    if not got:
        return None
    n = len(got)
    return {"message": f"{n} minor character{'s' if n != 1 else ''} had too little speech to copy, so Kodama gave "
                       f"{'them' if n != 1 else 'it'} matching voice{'s' if n != 1 else ''}.", "characters": got}


def _voice_words(w: str | None) -> str:
    """A voice-reference warning in plain words (older GPU runs wrote technical ones)."""
    w = (w or "").replace("Refine →", "Fix →")
    if m := re.search(r"only (\d+(?:\.\d+)?) ?s of (?:clean )?speech", w):
        return f"Only {float(m.group(1)):g} s of this voice was found, so its lines keep their own clip as the voice."
    if not w or re.search(r"\d+(?:\.\d+)?\s*(?:dB|s)\b|snr|embedding|cos", w, re.I):
        return "Kodama found no clean sample of this voice, so its lines keep their own clip as the voice."
    return w


def _fields(rule: dict) -> dict:
    m = {"dub_text": "dub_text", "character": "character", "emotion_hint": "emotion", "skip": "skip"}
    return {m[k]: v for k, v in rule.items() if k in m}


PATCHABLE = {"dub_text": str, "character": str, "emotion": str, "skip": bool,
             "new_take": bool, "stronger_emotion": bool, "more_room": bool, "emotion_from": (int, type(None)),
             "lower_original": (bool, type(None)), "voice_bank": (bool, type(None))}
MIX_FIXES = ("lower_original",)  # change only the mix (worker duck_extra): the line's voice stays cached
MORE_ROOM_S = 1.5


def _take(x: dict) -> dict | None:
    """The take fixes of a line or rule in API words (None: none)."""
    t = {"new_take": x.get("take_seed") is not None, "stronger_emotion": bool(x.get("emo_wide")),
         "emotion_from": x.get("emo_ref_line"), "more_room": bool(x.get("room_s"))}
    if x.get("duck_extra"):
        t["lower_original"] = True  # only when set: older clients see the same shape
    if x.get("force_bank"):
        t["voice_bank"] = True
    return t if any(v not in (None, False) for v in t.values()) else None


def _set_take(r: dict, k: str, v) -> None:
    key, val = {"new_take": ("take_seed", random.randrange(1, 2**31) if v else None),
                "stronger_emotion": ("emo_wide", True if v else None),
                "more_room": ("room_s", MORE_ROOM_S if v else None),
                "emotion_from": ("emo_ref_line", v),
                "lower_original": ("duck_extra", True if v else None),
                "voice_bank": ("force_bank", True if v else None)}[k]
    if val is None:
        r.pop(key, None)
    else:
        r[key] = val


def patch_lines(j: Job, changes: list[dict]) -> dict:
    """Save fixes as id rules in the clip's overrides.json (the same file the CLI user edits);
    the next prepare applies them. Returns the lines as they are now (with "pending")."""
    if not isinstance(changes, list) or not changes:
        raise BadRequest("bad_request", "Send {\"lines\": [{\"id\": 41, \"character\": \"Kimura\"}]}.",
                         "Only the changed fields: dub_text, character, emotion, skip.")
    known = {l["id"] for l in lines(j)["lines"]}
    ov = _read_overrides(j)
    rules = ov.setdefault("lines", [])
    for c in changes:
        if not isinstance(c, dict) or c.get("id") not in known:
            raise BadRequest("line_not_found", f"No line {c.get('id') if isinstance(c, dict) else c!r} in this job.",
                             "Use the ids from GET /v1/jobs/{id}/lines.")
        bad = [k for k in c if k != "id" and (k not in PATCHABLE or not isinstance(c[k], PATCHABLE[k])
                                              or (isinstance(c[k], bool) and PATCHABLE[k] not in (bool, (bool, type(None))))
                                              or (k == "emotion_from" and c[k] is not None and (c[k] not in known or c[k] == c["id"])))]
        if bad:
            raise BadRequest("bad_field", f"Line {c['id']}: cannot change {', '.join(bad)} this way.",
                             "Changeable: dub_text (text), character (text), emotion (text), skip, new_take, "
                             "stronger_emotion, more_room, lower_original, voice_bank (true/false), emotion_from (another line's id or null).")
        r = next((x for x in rules if x.get("id") == c["id"] and "match" not in x and x.get("by") == "app"), None)
        if r is None:
            r = {"id": c["id"], "by": "app"}
            rules.append(r)  # after the hand-written rules: the app's fix wins
        for k, v in c.items():
            if k in ("new_take", "stronger_emotion", "more_room", "emotion_from", "voice_bank", *MIX_FIXES):
                _set_take(r, k, v)
            elif k != "id":
                r["emotion_hint" if k == "emotion" else k] = v
    _write_overrides(j, ov)
    return lines(j)


def _write_overrides(j: Job, ov: dict) -> None:
    p = _overrides_path(j)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(ov, ensure_ascii=False, indent=2) + "\n")
    tmp.replace(p)


def revert_line(j: Job, lid: int, version: int) -> dict:
    """Make an earlier version's settings the line's pending fix (docs/API.md "Line versions")."""
    v = lineversions.get(j, lid, version)
    if v is None:
        raise NotFound("version_not_found", f"Line {lid} has no version {version}.",
                       "Use the versions from GET /v1/jobs/{id}/lines/{line}/versions.")
    ov = _read_overrides(j)
    rules = ov.setdefault("lines", [])
    r = next((x for x in rules if x.get("id") == lid and "match" not in x and x.get("by") == "app"), None)
    if r is None:
        r = {"id": lid, "by": "app"}
        rules.append(r)
    for k in lineversions.FIELDS:
        if v.get(k) is not None:
            r[k] = v[k]
    for k in lineversions.TAKE_KEYS:
        r.pop(k, None)
    r.update(v.get("take") or {})
    _write_overrides(j, ov)
    return lines(j)


# ---------------------------------------------------------------------- system scan
def _cmd(args: list[str]) -> str:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def system(meter) -> dict:
    mac = platform.system() == "Darwin"
    chip = _cmd(["sysctl", "-n", "machdep.cpu.brand_string"]).strip() if mac else platform.processor()
    ram = int(_cmd(["sysctl", "-n", "hw.memsize"]).strip() or 0) / 2**30 if mac else None
    disk = shutil.disk_usage(DATA_ROOT).free / 1e9
    nv = _cmd(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"]).strip() if shutil.which("nvidia-smi") else ""
    if nv:
        name, mem = [x.strip() for x in nv.splitlines()[0].split(",")]
        gpu = {"kind": "nvidia", "name": name, "vram_gb": round(float(mem) / 1024, 1)}
    elif mac and platform.machine() == "arm64":
        gpu = {"kind": "apple", "name": chip, "vram_gb": None}
    else:
        gpu = {"kind": "none", "name": None, "vram_gb": None}
    ff = re.search(r"ffmpeg version (\S+)", _cmd(["ffmpeg", "-version"]))
    from importlib.metadata import version  # noqa: PLC0415

    from ..providers.llm import default  # noqa: PLC0415

    gpu_prov = []
    for p in gpus.PROVIDERS:
        row = {**gpus.get(p).status(), "label": gpus.get(p).label}
        if p == "manual":  # the user's own notebook session: nothing the engine can count
            row["note"] = "You run the notebook yourself; its GPU time is not tracked here."
        elif p != "local":
            row["quota"] = meter.quota_text(p)
            row["usage"] = meter.usage(p)
        gpu_prov.append(row)
    llm = [{"id": p["id"], "status": p.get("status") or "ready", "requests_today": p["requests_today"],
            "limit_per_day": p["limit_per_day"]} for p in default().status(meter)]
    from . import local_gpu  # noqa: PLC0415

    lg = local_gpu.status()
    osname = f"macOS {platform.mac_ver()[0]}" if mac else f"{platform.system()} {platform.release()}"
    return {"os": osname, "chip": chip, "ram_gb": round(ram) if ram else None, "disk_free_gb": round(disk),
            "gpu": gpu, "components": {"ffmpeg": ff[1] if ff else None, "engine": version("kodama-engine"),
                                       "local_tts": lg["state"] == "ready", "python": platform.python_version()},
            "local_gpu": lg,
            "providers": {"gpu": gpu_prov, "llm": llm}, "data_root": str(DATA_ROOT), "pid": os.getpid()}


def tagged_job(video: Path) -> dict | None:
    """`kodama_job` of POST /v1/source: the job a dubbed MKV belongs to (its hidden tag), or None for any other
    video. `known`: the job is still in the Library; `cache`: its dub cache (lines, GPU results) is still there,
    so Watch & review and Fix work; without it the job can be prepared again (no GPU)."""
    from . import follow  # noqa: PLC0415

    if Path(video).suffix.lower() != ".mkv" or not (jid := follow.job_tag(Path(video))):
        return None
    st = Store(persist_events=False)
    try:
        try:
            j = st.get(jid)
        except KeyError:
            return {"id": jid, "known": False, "state": None, "cache": False, "title": None}
        return {"id": j.id, "known": True, "state": j.state.value,
                "cache": (clip_dir(j) / "job" / "lines.json").exists() if j.clip_id else False,
                "title": Path(j.file).stem, "is_output": bool(j.output) and Path(j.output) == Path(video)}
    finally:
        st.close()

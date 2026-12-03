"""What both the CLI (`uv run job`) and the API server (`uv run engine serve`) do with jobs:
create, prepare a start, read and fix lines, the system scan. No printing, no HTTP here."""

from __future__ import annotations

import json
import os
import platform
import re
import shutil
import subprocess
from pathlib import Path

from ..paths import DATA_ROOT
from . import review
from ..providers import gpu as gpus
from . import preflight
from .runner import clip_id_for
from .states import InvalidTransition, State
from .store import Job, Store

S = State


class BadRequest(Exception):
    def __init__(self, code: str, message: str, action: str):
        super().__init__(message)
        self.code, self.message, self.action = code, message, action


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
               evaluate: bool = True, tts_quality: str = "fast", gpu_fallback: list[str] | None = None) -> Job:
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
    if sub_track is not None:
        opts["sub_track"] = sub_track
    if subs:
        opts["subs"] = str(Path(subs).expanduser().resolve())
    out = str(Path(output_dir).expanduser().resolve()) if output_dir else None
    return store.create(str(p), opts, out, gpu, clip_id_for(str(p), opts))


def ready_to_start(store: Store, j: Job, gpu: str | None = None) -> Job:
    """Move a job into a state the runner can continue from (or raise InvalidTransition)."""
    from ..providers import remote  # noqa: PLC0415

    if gpu and gpu != j.gpu_provider:
        if gpu not in gpus.PROVIDERS:
            raise BadRequest("unknown_provider", f"There is no GPU provider called {gpu!r}.",
                             f"Choose one of: {', '.join(gpus.PROVIDERS)}.")
        j = store.update(j.id, gpu_provider=gpu)
    if j.state == S.FAILED:
        return store.transition(j.id, S.QUEUED, "started again")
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
    d = clip_dir(j)
    rep_p, job_p = d / "results" / "report.json", d / "job" / "lines.json"
    report = json.loads(rep_p.read_text()) if rep_p.exists() else {}
    if report.get("clip_id") not in (None, j.clip_id):
        report = {}
    src = report.get("lines") or (json.loads(job_p.read_text())["lines"] if job_p.exists() else None)
    if src is None:
        raise BadRequest("not_prepared", "This job has no script yet.", "Start the job: the script is made while preparing.")
    doubt = {x.get("line") for x in report.get("speaker_disagreements") or [] if "line" in x}
    pend = {r["id"]: r for r in _read_overrides(j)["lines"] if "id" in r and "match" not in r and r.get("by") == "app"}
    metrics = review.eval_metrics(j) if report else {}
    renamed = review.name_pending(j, src) if report else set()
    out = []
    for ln in src:
        flags = []
        if ln.get("needs_rewrite"):
            flags.append("too_long" if ln["needs_rewrite"].get("problem") == "too long" else "too_short")
        if ln["id"] in doubt:
            flags.append("wrong_voice?")
        if isinstance(ln.get("voice_sim"), (int, float)) and ln["voice_sim"] < 0.3:
            flags.append("weak_voice_match")
        m = metrics.get(ln["id"]) or {}
        flags += [f for f in review.eval_flags(m) if f not in flags]
        row = {"id": ln["id"], "start": ln["start"], "end": ln["end"], "sub_text": ln["sub_text"],
               "dub_text": ln.get("dub_text", ""), "character": ln.get("character"),
               "emotion": ln.get("emotion_hint"), "skip": bool(ln.get("skip")), "flags": flags,
               "warnings": ln.get("warnings") or [], "heard": m.get("heard")}
        if (r := pend.get(ln["id"])) and any(row[k] != v for k, v in _fields(r).items()):
            row.update(_fields(r))
            row["pending"] = True
        if ln["id"] in renamed:
            row["pending"] = True
        out.append(row)
    chars = [s["name"] for s in report.get("speakers") or [] if s.get("type", "character") == "character" and s.get("name")]
    for row in out:
        if row["character"] and row["character"] not in chars:
            chars.append(row["character"])
    return {"job": j.id, "dubbed": bool(report), "evaluated": bool(metrics), "series": review.series(j),
            "characters": chars, "lines": out}


def _fields(rule: dict) -> dict:
    m = {"dub_text": "dub_text", "character": "character", "emotion_hint": "emotion", "skip": "skip"}
    return {m[k]: v for k, v in rule.items() if k in m}


PATCHABLE = {"dub_text": str, "character": str, "emotion": str, "skip": bool}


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
        bad = [k for k in c if k != "id" and (k not in PATCHABLE or not isinstance(c[k], PATCHABLE[k]))]
        if bad:
            raise BadRequest("bad_field", f"Line {c['id']}: cannot change {', '.join(bad)} this way.",
                             "Changeable: dub_text (text), character (text), emotion (text), skip (true/false).")
        r = next((x for x in rules if x.get("id") == c["id"] and "match" not in x and x.get("by") == "app"), None)
        if r is None:
            r = {"id": c["id"], "by": "app"}
            rules.append(r)  # after the hand-written rules: the app's fix wins
        for k, v in c.items():
            if k != "id":
                r["emotion_hint" if k == "emotion" else k] = v
    p = _overrides_path(j)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(ov, ensure_ascii=False, indent=2) + "\n")
    tmp.replace(p)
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

    gpu_prov = [{**gpus.get(p).status(), "label": gpus.get(p).label, "quota": meter.quota_text(p)} for p in gpus.PROVIDERS]
    llm = [{"id": p["id"], "status": p.get("status") or "ready", "requests_today": p["requests_today"],
            "limit_per_day": p["limit_per_day"]} for p in default().status(meter)]
    osname = f"macOS {platform.mac_ver()[0]}" if mac else f"{platform.system()} {platform.release()}"
    return {"os": osname, "chip": chip, "ram_gb": round(ram) if ram else None, "disk_free_gb": round(disk),
            "gpu": gpu, "components": {"ffmpeg": ff[1] if ff else None, "engine": version("dubpoc"),
                                       "local_tts": False, "python": platform.python_version()},
            "providers": {"gpu": gpu_prov, "llm": llm}, "data_root": str(DATA_ROOT), "pid": os.getpid()}

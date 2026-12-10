"""M5b quick fixes (docs/API.md "Quick fixes"): who a line sounds like, a re-adapted line, and the user's
own description of problems turned into proposed fixes. Nothing here saves anything: the app shows the
results, the user confirms, and the fixes go through PATCH /lines and PATCH /names like any other fix.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from pydantic import BaseModel

from .. import llm
from ..adapt import MAX_WPS, MIN_WPS, target_s
from ..paths import COLAB_DIR, DATA_ROOT
from . import review, service

ASK = llm.ask  # tests replace it (no network)
KINDS = ("wrong_voice", "wrong_words", "too_fast", "cut_off", "wrong_emotion", "keep_original", "name")
_BANKS: dict[tuple[str, float], object] = {}


def _clip(j) -> Path:
    return DATA_ROOT / "work" / "clips" / (j.clip_id or "-")


def _report(j) -> dict:
    p = _clip(j) / "results" / "report.json"
    try:
        r = json.loads(p.read_text())
    except (OSError, ValueError):
        return {}
    return r if r.get("clip_id") in (None, j.clip_id) else {}


def _line(j, lid: int) -> dict:
    for ln in service.lines(j)["lines"]:
        if ln["id"] == lid:
            return ln
    raise service.NotFound("line_not_found", f"No line {lid} in this job.", "Use the ids from GET /v1/jobs/{id}/lines.")


def _job_line(j, lid: int) -> dict:
    p = _clip(j) / "job" / "lines.json"
    try:
        return next(x for x in json.loads(p.read_text())["lines"] if x["id"] == lid)
    except (OSError, ValueError, StopIteration, KeyError):
        return {}


def _budget(t: float) -> str:
    lo, hi = max(1, int(t * MIN_WPS)), max(1, round(t * MAX_WPS))
    return f"{lo}-{hi} words"


# ------------------------------------------------------------------ wrong voice: top audio matches
def _similarities(vocals: Path, a: float, b: float, banks: dict[str, Path]) -> dict[str, float]:
    """Speaker-embedding similarity of vocals[a:b] to each bank (ONNX on this Mac's CPU)."""
    sys.path.insert(0, str(COLAB_DIR))
    import speaker_embed as se  # noqa: PLC0415

    wav = se.load16k(vocals)
    clip = wav[int(a * se.SR): int(b * se.SR)]
    me = se.embed(clip)
    if me is None:
        return {}
    out = {}
    for name, p in banks.items():
        k = (str(p), p.stat().st_mtime)
        if k not in _BANKS:
            _BANKS[k] = se.embed(se.load16k(p))
        e = _BANKS[k]
        if e is not None:
            out[name] = float(me @ e / ((me @ me) ** 0.5 * (e @ e) ** 0.5 + 1e-9))
    return out


SIMILARITIES = _similarities


def voices(j, lid: int) -> dict:
    _line(j, lid)
    rep = _report(j)
    res = _clip(j) / "results"
    ln = next((x for x in rep.get("lines") or [] if x["id"] == lid), None)
    banks = {s["name"]: res / s["bank"]["file"] for s in rep.get("speakers") or []
             if s.get("type", "character") == "character" and s.get("name") and s.get("bank")
             and (res / s["bank"]["file"]).exists()}
    if not ln or not banks or not (res / "vocals.flac").exists():
        return {"line": lid, "matches": []}
    a, b = ln.get("place", ln["start"]), ln.get("place_end", ln["end"])
    if b - a < 0.6:  # too short for a stable embedding: widen to the subtitle slot
        a, b = min(a, ln["start"]), max(b, ln["end"])
    sims = SIMILARITIES(res / "vocals.flac", a, b, banks)
    top = sorted(sims.items(), key=lambda kv: -kv[1])[:3]
    return {"line": lid, "matches": [{"character": c, "score": round(s, 3)} for c, s in top]}


# ------------------------------------------------------------------ wrong words / too fast: re-adapt
class _Text(BaseModel):
    id: int
    dub_text: str


class _Texts(BaseModel):
    lines: list[_Text]


ADAPT_SYSTEM = """You write English anime dub lines. Each line must sound natural when spoken aloud by a voice
actor and fit the Japanese actor's speaking time (target_s) within the given word budget. Keep names as
given. Keep stammers ("I-I") only if the subtitle has them. Answer with JSON: {"lines": [{"id", "dub_text"}]}."""


def _ask_unavailable(e: Exception) -> service.Unavailable:
    return service.Unavailable("llm_unavailable", f"No language model answered ({str(e)[:160]}).",
                               "Check the Gemini/Groq keys in Settings, or try again in a minute.")


def adapt(j, lid: int, mode: str) -> dict:
    if mode not in ("subtitle", "shorter"):
        raise service.BadRequest("bad_request", "\"mode\" must be \"subtitle\" or \"shorter\".", "See docs/API.md.")
    ln = _line(j, lid)
    jl = _job_line(j, lid)
    rep = next((x for x in _report(j).get("lines") or [] if x["id"] == lid), {})
    t = float(rep.get("target_len") or (target_s(jl) if jl else ln["end"] - ln["start"]))
    budget = _budget(t if mode == "subtitle" else max(0.3, t * 0.85))
    rows = service.lines(j)["lines"]
    k = next(i for i, r in enumerate(rows) if r["id"] == lid)
    ctx = [{"id": r["id"], "character": r["character"], "subtitle": r["sub_text"], "dub": r["dub_text"]}
           for r in rows[max(0, k - 2): k + 3] if r["id"] != lid]
    task = ("Re-adapt this line from its subtitle." if mode == "subtitle" else
            "The current dub line is too fast to say in the time. Write a SHORTER version with the same meaning.")
    item = {"id": lid, "character": ln["character"], "subtitle": ln["sub_text"], "current_dub": ln["dub_text"],
            "target_s": round(t, 2), "word_budget": budget}

    def render(_items: list) -> str:
        return f"{task}\nLine: {json.dumps(item, ensure_ascii=False)}\nContext (neighbouring lines): " \
               f"{json.dumps(ctx, ensure_ascii=False)}"

    try:
        from .. import glossary  # noqa: PLC0415
        from . import style as st  # noqa: PLC0415

        rules = st.rules(glossary.load(Path(j.file).stem).get("style")) if j.file else ""  # the series' style
        out, prov = ASK("quick fix adapt", [item], render, _Texts, system=ADAPT_SYSTEM + ("\n" + rules if rules else ""),
                        temperature=0.5, out_per_item=60)
    except RuntimeError as e:
        raise _ask_unavailable(e) from None
    text = next((x.dub_text.strip() for x in out.lines if x.id == lid), None) or (out.lines[0].dub_text.strip() if out.lines else "")
    if not text:
        raise service.Unavailable("llm_unavailable", "The language model gave no line.", "Try again.")
    return {"line": lid, "dub_text": text, "target_s": round(t, 2), "words": budget, "provider": prov}


# ------------------------------------------------------------------ describe the problem
class _Fix(BaseModel):
    kind: str
    line: int | None = None
    character: str | None = None
    dub_text: str | None = None
    emotion: str | None = None
    name: str | None = None
    say: str | None = None
    why: str = ""


class _Fixes(BaseModel):
    fixes: list[_Fix]


DESCRIBE_SYSTEM = """You help fix an English AI dub of an anime episode. The user describes problems in their own
words. Turn them into fixes on specific lines of the script below (times are video times, m:ss). Kinds:
wrong_voice (the line is spoken by another character: give "character", one of the listed characters),
wrong_words (give the corrected "dub_text"), too_fast (give a shorter "dub_text" within the line's word budget),
cut_off (the end of the line is cut), wrong_emotion (give the wanted "emotion" in one or two words),
keep_original (keep the Japanese voice), name (a name is pronounced wrong: give "name" exactly as listed and
"say", a phonetic spelling the voice model will read). Pick the line(s) by time, character and content; a time
in the text is roughly when the line plays. Only propose what the user asked for. Add a short "why" for each.
Answer with JSON: {"fixes": [{"kind", "line", "character", "dub_text", "emotion", "name", "say", "why"}]}."""


def _clock(s: float) -> str:
    s = max(0, int(round(s)))
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def describe(j, text: str, at_s: float | None = None) -> dict:
    text = (text or "").strip() if isinstance(text, str) else ""
    if not text or len(text) > 1000:
        raise service.BadRequest("bad_request", "Describe the problem in a sentence or two (up to 1000 characters).",
                                 "For example: \"Ippo sounds bored at 12:40\".")
    info = service.lines(j)
    rows = [r for r in info["lines"]]
    m = review.media(j) if j.output else None
    off = float((m or {}).get("line_offset_s") or 0.0)
    jls = {}
    try:
        jls = {x["id"]: x for x in json.loads((_clip(j) / "job" / "lines.json").read_text())["lines"]}
    except (OSError, ValueError, KeyError):
        pass
    names = review.names(j, rows)["names"]
    script = "\n".join(
        f"#{r['id']} [{_clock(r['start'] + off)}-{_clock(r['end'] + off)}] {r['character'] or '?'}"
        f"{' (original voice kept)' if r['skip'] else ''}: \"{r['dub_text']}\" (subtitle: \"{r['sub_text']}\"; "
        f"budget {_budget(target_s(jls[r['id']]) if r['id'] in jls else r['end'] - r['start'])})"
        for r in rows)
    head = (f"Characters: {', '.join(info['characters'])}\n"
            f"Names (as the voice model reads them): {', '.join(n['name'] + ' = ' + n['say'] for n in names) or 'none'}\n"
            + (f"The player is at {_clock(at_s)}.\n" if at_s is not None else ""))

    def render(_items: list) -> str:
        return f"{head}\nScript:\n{script}\n\nThe user says: {text}"

    try:
        out, prov = ASK("quick fix describe", [text], render, _Fixes, list_field="fixes", system=DESCRIBE_SYSTEM,
                        temperature=0.2, out_per_item=400)
    except RuntimeError as e:
        raise _ask_unavailable(e) from None
    by_id = {r["id"]: r for r in rows}
    fixes, name_fixes, skipped = [], [], []
    for f in out.fixes:
        if f.kind == "name":
            n = next((x for x in names if f.name and x["name"].lower() == f.name.lower()), None)
            if n and f.say and f.say.strip() and f.say.strip() != n["say"]:
                name_fixes.append({"name": n["name"], "say": f.say.strip()[:60], "lines": n["lines"], "why": f.why})
            else:
                skipped.append(f"the name {f.name or '?'}")
            continue
        r = by_id.get(f.line) if f.line is not None else None
        if f.kind not in KINDS or r is None:
            skipped.append(f.why or f.kind)
            continue
        change: dict = {}
        if f.kind == "wrong_voice" and f.character and f.character != r["character"]:
            change = {"character": f.character}
        elif f.kind in ("wrong_words", "too_fast") and f.dub_text and f.dub_text.strip() != r["dub_text"]:
            change = {"dub_text": f.dub_text.strip()}
        elif f.kind == "cut_off":
            change = {"more_room": True, "new_take": True}
        elif f.kind == "wrong_emotion":
            change = {"new_take": True, "stronger_emotion": True, **({"emotion": f.emotion.strip()} if f.emotion else {})}
        elif f.kind == "keep_original" and not r["skip"]:
            change = {"skip": True}
        if not change:
            skipped.append(f.why or f"{f.kind} on line {f.line}")
            continue
        fixes.append({"line": r["id"], "kind": f.kind, "change": change, "why": f.why})
    note = ("Could not turn into a fix: " + "; ".join(skipped) + ".") if skipped else ""
    if not fixes and not name_fixes and not note:
        note = "No fix found in that description. Name the character, the time or the words."
    return {"fixes": fixes, "names": name_fixes, "note": note, "provider": prov}

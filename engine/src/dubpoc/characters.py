"""Who says each line? Gemini's guess from dialogue context (text only, cached)."""

from __future__ import annotations

import hashlib
import json
import re
import time
from pathlib import Path

from pydantic import BaseModel, Field



class Guess(BaseModel):
    id: int
    character: str = Field(description="Character name, a short role, or 'unknown'")
    confidence: str = Field(description="high | medium | low")


class Guesses(BaseModel):
    lines: list[Guess]


WHY_NOT_GEMINI: list[str | None] = [None]  # set by attribute(): why Gemini did not answer (for the warning)

PROMPT = """\
These are consecutive English subtitle lines of one anime scene (series: {series}).
Say which character SPEAKS each line in "lines". Use dialogue logic: who answers whom,
forms of address (a person rarely says their own name), stammering and speech style,
gaps between lines, and what you know about the series.
- Only people speak: never answer with a place, gym or team. Not speakers: {places}.
- A given and a family name of one person are ONE character: {aliases}. Use the last one.
- The person NAMED in a line is usually the one being addressed or talked about, not the
  speaker. A line that answers a question has a different speaker than the question.
- Characters who are never named in the subtitles (coach, referee, announcer, foreign
  opponent) are common: give each a stable role or their known name from the series.
- Use one consistent name per character: the name used in the subtitles where possible
  (known names: {names}). For an unnamed speaker use a short stable role ("Reporter 1").
- One entry per id. Text only: if the context does not decide it, say "unknown" rather
  than guess. "before" and "after" are context only; do not label them.
"""


def _render(part: list[dict], lines: list[dict], context: tuple[list[str], list[str]], series: str, names: dict) -> str:
    """The prompt for `part` of the lines (all of them for Gemini; a window for Groq, with the
    subtitles just before and after it as context)."""
    if len(part) == len(lines):
        before, after = context
    else:
        texts = context[0] + [l["sub_text"] for l in lines] + context[1]
        pos = {l["id"]: k + len(context[0]) for k, l in enumerate(lines)}
        a, b = pos[part[0]["id"]], pos[part[-1]["id"]]
        before, after = texts[max(0, a - 8) : a], texts[b + 1 : b + 5]
    payload = {"before": before, "after": after,
               "lines": [{"id": l["id"], "start": round(l["start"], 1), "end": round(l["end"], 1),
                          "text": l["sub_text"], **({"speaker": l["sub_speaker"]} if l.get("sub_speaker") else {})}
                         for l in part]}
    return PROMPT.format(series=series, names=", ".join(people(names)), places=", ".join(places(names)) or "-",
                         aliases="; ".join(f"{a} = {b}" for a, b in aliases(lines, names).items()) or "-") + (
        "- A line with \"speaker\" is labelled by the subtitle file itself: that is who says it. Use those names.\n"
        if any(l.get("sub_speaker") for l in part) else "") + json.dumps(payload, ensure_ascii=False, indent=1)


def _prompt(lines: list[dict], context: tuple[list[str], list[str]], series: str, names: dict,
            cache_dir: Path) -> tuple[str, Path]:
    prompt = _render(lines, lines, context, series, names)
    return prompt, cache_dir / f"characters_{hashlib.sha256(prompt.encode()).hexdigest()[:16]}.json"


def places(names: dict) -> list[str]:
    return [n for n, e in names.items() if e.get("kind") in ("place", "group")]


def people(names: dict) -> list[str]:
    return [n for n in names if n not in places(names)]


def aliases(lines: list[dict], names: dict) -> dict[str, str]:
    """{"Ryuhei": "Sawamura"} from full names written out in the subtitles."""
    out, text = {}, " \n ".join(l["sub_text"] for l in lines)
    for a in people(names):
        for b in people(names):
            # both orders can occur; the name used more often on its own is the one to keep
            n_a, n_b = (len(re.findall(rf"\b{re.escape(x)}\b", text)) for x in (a, b))
            if a != b and (n_b, b) > (n_a, a) and re.search(rf"\b({re.escape(a)} {re.escape(b)}|{re.escape(b)} {re.escape(a)})\b", text):
                out[a] = b
    return out


def is_weak(model: str) -> bool:
    return "lite" in model or model.startswith("failed")


def from_subtitles(lines: list[dict]) -> int:
    """Lines whose speaker the subtitle file names (ASS "Name" field)."""
    return sum(bool(l.get("sub_speaker")) for l in lines)


def all_named(lines: list[dict]) -> bool:
    return bool(lines) and from_subtitles(lines) == len(lines)


def pending(lines: list[dict], context, series: str, names: dict, cache_dir: Path, redo: bool = False) -> int:
    """Requests attribute() will make (the whole episode goes in one, for consistent names)."""
    if all_named(lines):
        return 0
    c = _prompt(lines, context, series, names, cache_dir)[1]
    return int(not c.exists() or (redo and is_weak(json.loads(c.read_text())["model"])))


def attribute(lines: list[dict], context: tuple[list[str], list[str]], series: str, names: dict,
              cache_dir: Path, redo: bool = False) -> str:
    """Sets character / character_confidence on every line. Returns the model used ("subtitles" when the
    subtitle file names every speaker; "failed: ..." when nothing answered)."""
    WHY_NOT_GEMINI[0] = None
    if all_named(lines):
        data = old = None
        cache = None
    else:
        prompt, cache = _prompt(lines, context, series, names, cache_dir)
        data = json.loads(cache.read_text()) if cache.exists() else None
        old = data
        if data and redo and is_weak(data["model"]):
            data = None
    if not data and cache is not None:
        from . import llm  # noqa: PLC0415

        try:
            g, m = llm.ask("speaker attribution", lines, lambda part: _render(part, lines, context, series, names),
                           Guesses, rounds=3, out_per_item=30, thinking=True,
                           skip=lambda p: old is not None and llm.is_weak(p))  # keep a strong earlier answer
            if len(g.lines) < 0.9 * len(lines):
                raise RuntimeError(f"only {len(g.lines)} of {len(lines)} lines answered")
            data = {"model": m, "lines": [x.model_dump() for x in g.lines]}
            if not m.startswith("gemini") and (why := llm.gemini_reason()):
                data["gemini_not_used"] = why
            cache.write_text(json.dumps(data, ensure_ascii=False, indent=2))
        except RuntimeError as e:
            print(f"  {e}")
            WHY_NOT_GEMINI[0] = llm.gemini_reason()
    data = data or old
    alias, not_people = aliases(lines, names), {n.lower() for n in places(names)}
    by_id = {x["id"]: x for x in (data or {}).get("lines", [])}
    for l in lines:
        g = by_id.get(l["id"], {})
        l["character"] = (g.get("character") or "unknown").strip() or "unknown"
        for a, b in alias.items():
            if l["character"].lower() in (a.lower(), f"{a} {b}".lower(), f"{b} {a}".lower()):
                l["character"] = b
        if l["character"].lower() in not_people:
            l["character"] = "unknown"
        l["character_confidence"] = g.get("confidence", "low")
        if l.get("sub_speaker"):  # the subtitle file says who speaks: that beats any guess
            l["character"], l["character_confidence"] = l["sub_speaker"], "subtitles"
    if all_named(lines):
        return "subtitles"
    if why := (data or {}).get("gemini_not_used"):
        WHY_NOT_GEMINI[0] = why
    return (data or {}).get("model", "failed: grouping by voice only")


def check(lines: list[dict], model: str, why_not_gemini: str | None = None) -> dict:
    """Where the speaker names came from and whether they can be trusted. A "warning" (message + action, the
    API's error shape) is set whenever speakers could not really be identified, so it never fails silently."""
    dubbed = [l for l in lines if not l.get("skip")] or lines
    n = len(dubbed)
    unknown = sum((l.get("character") or "unknown") == "unknown" for l in dubbed)
    named = from_subtitles(dubbed)
    counts: dict[str, int] = {}
    for l in dubbed:
        counts[l.get("character") or "unknown"] = counts.get(l.get("character") or "unknown", 0) + 1
    top, top_n = max(counts.items(), key=lambda kv: kv[1]) if counts else ("", 0)
    source = ("subtitles" if named == n else "subtitles + language model" if named else
              "none" if model.startswith("failed") else "language model")
    out = {"source": source, "model": None if source == "subtitles" else model, "lines": n, "unknown": unknown,
           "from_subtitles": named, "warning": None}
    by = f" (guessed by {model})" if model and not model.startswith("failed") else ""
    if by and not model.startswith("gemini") and (why := why_not_gemini or WHY_NOT_GEMINI[0]):
        by = f" (guessed by {model}, because Gemini could not answer: {why})"
    fix = "Set the right character on those lines with Fix → Wrong voice."
    why = why_not_gemini or WHY_NOT_GEMINI[0]
    tech = (f"{unknown} of {n} lines without a speaker{by or f' ({model or 'no model'})'}"
            + (f"; Gemini: {why}" if why and "Gemini could not answer" not in by else "")
            + f"; {named} named by the subtitles.")
    if n and source == "none":
        w = {"message": "Speakers couldn't be named, so every line is grouped by voice only.", "action": fix}
    elif n and unknown / n >= 0.25:
        w = {"message": f"Speakers couldn't be named for {unknown} of {n} lines.", "action": fix}
    elif n >= 12 and named < n and top != "unknown" and top_n / n >= 0.6 and len(counts) <= 3:
        w = {"message": f"{top_n} of {n} lines were given to one speaker ({top}); the speakers may be wrong.",
             "action": fix}
    else:
        return out
    w["details"] = tech  # the technical words, behind "Details" in the app
    from . import llm  # noqa: PLC0415

    if (source == "none" or not model.startswith("gemini")) and llm.out_models():
        from .core import quota  # noqa: PLC0415

        # Gemini's free daily quota is used up: plain words; the app names the reset in local time, and the engine
        # names the speakers again by itself after it (Engine.auto_name_speakers)
        w = {**w, "code": "llm_quota", "retry_at": round(quota.next_reset("day", kind="gemini"), 0),
             "message": "Gemini's free limit for today is used up, so speakers couldn't be named"
                        + ("" if source == "none" else f" for {unknown} of {n} lines") + ".",
             "action": "Kodama will name them automatically after it resets, or set them yourself with Fix → Wrong voice."}
    out["warning"] = w
    return out


QUOTA_WORDS = ("429", "resource_exhausted", "quota", "rate limit", "rate-limit", "too many requests")


def friendly(w: dict | None, prepared_at: float | None = None) -> dict | None:
    """A speaker warning in today's words, also for jobs prepared before them (technical text, "Refine"):
    plain message + action, the old words behind "Details"; Gemini's quota as `code: llm_quota`."""
    if not w:
        return w
    w = {k: (v.replace("Refine →", "Fix →").replace("Refine ->", "Fix →") if isinstance(v, str) else v)
         for k, v in w.items()}
    if w.get("details") or w.get("code"):
        return w
    old = " ".join(x for x in (w.get("message"), w.get("action")) if x)
    low = old.lower()
    m = re.search(r"(\d+) of (\d+) lines", old)
    part = f" for {m.group(1)} of {m.group(2)} lines" if m else ""
    fix = "Set the right character on those lines with Fix → Wrong voice."
    if any(q in low for q in QUOTA_WORDS):
        from .core import quota  # noqa: PLC0415

        at = quota.next_reset("day", kind="gemini", now=prepared_at) if prepared_at else None
        if at and at > time.time():
            return {"code": "llm_quota", "retry_at": round(at, 0), "details": old,
                    "message": f"Gemini's free limit for today is used up, so speakers couldn't be named{part}.",
                    "action": "Kodama will name them automatically after it resets, or set them yourself with "
                              "Fix → Wrong voice."}
        return {"code": "llm_quota", "details": old,
                "message": f"Gemini's free limit was used up when this video was prepared, so speakers couldn't be "
                           f"named{part}.", "action": fix}
    if "one speaker" in low or "may be wrong" in low:
        msg = w.get("message") if len(w.get("message") or "") < 110 and ":" not in (w.get("message") or "") \
            else "Most lines were given to one speaker; the speakers may be wrong."
        return {"message": msg, "action": fix, "details": old}
    return {"message": f"Speakers couldn't be named{part}." if part else
            "Speakers couldn't be named, so lines are grouped by voice only.", "action": fix, "details": old}

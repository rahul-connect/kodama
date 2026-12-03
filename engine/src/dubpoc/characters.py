"""Who says each line? Gemini's guess from dialogue context (text only, cached)."""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path

from pydantic import BaseModel, Field



class Guess(BaseModel):
    id: int
    character: str = Field(description="Character name, a short role, or 'unknown'")
    confidence: str = Field(description="high | medium | low")


class Guesses(BaseModel):
    lines: list[Guess]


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
                          "text": l["sub_text"]} for l in part]}
    return PROMPT.format(series=series, names=", ".join(people(names)), places=", ".join(places(names)) or "-",
                         aliases="; ".join(f"{a} = {b}" for a, b in aliases(lines, names).items()) or "-") + json.dumps(payload, ensure_ascii=False, indent=1)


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


def pending(lines: list[dict], context, series: str, names: dict, cache_dir: Path, redo: bool = False) -> int:
    """Requests attribute() will make (the whole episode goes in one, for consistent names)."""
    c = _prompt(lines, context, series, names, cache_dir)[1]
    return int(not c.exists() or (redo and is_weak(json.loads(c.read_text())["model"])))


def attribute(lines: list[dict], context: tuple[list[str], list[str]], series: str, names: dict,
              cache_dir: Path, redo: bool = False) -> str:
    """Sets character / character_confidence on every line. Returns the model used."""
    prompt, cache = _prompt(lines, context, series, names, cache_dir)
    data = json.loads(cache.read_text()) if cache.exists() else None
    old = data
    if data and redo and is_weak(data["model"]):
        data = None
    if not data:
        from . import llm  # noqa: PLC0415

        try:
            g, m = llm.ask("speaker attribution", lines, lambda part: _render(part, lines, context, series, names),
                           Guesses, rounds=3, out_per_item=30, thinking=True,
                           skip=lambda p: old is not None and llm.is_weak(p))  # keep a strong earlier answer
            if len(g.lines) < 0.9 * len(lines):
                raise RuntimeError(f"only {len(g.lines)} of {len(lines)} lines answered")
            data = {"model": m, "lines": [x.model_dump() for x in g.lines]}
            cache.write_text(json.dumps(data, ensure_ascii=False, indent=2))
        except RuntimeError as e:
            print(f"  {e}")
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
    return (data or {}).get("model", "failed: grouping by voice only")

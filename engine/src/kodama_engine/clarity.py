"""Is a dub line still clear? Meaning and natural English come first; timing is fitted with time (borrowed silence,
a little speed), not by cutting words. Shared by the dub script (adapt.adapt_lines: flagged lines are rewritten in ONE
batched request) and POST /v1/jobs/{id}/clarity (a finished job: proposed rewrites, no GPU).

Flags (only for dubbed lines):
- "shortened": the source has 4+ words and the dub keeps under 60 % of them, or the dub is one or two words while the
  source has more,
- "name_lost": a name of the source (a known name, a word with an honorific, a capitalised word inside a sentence)
  is missing from the dub,
- "question_lost": the source asks something, the dub doesn't."""
from __future__ import annotations

import json
import re
from typing import Any

from pydantic import BaseModel

BORROW_S = 0.4  # silence a line may borrow before / after itself (never overlapping another line)
TTS_SPEEDUP = 1.15  # the voice may speak this much faster (placement.TEMPO_CAP)
MIN_KEEP = 0.6  # a source of 4+ words keeps at least this share of its words
MIN_SRC_WORDS = 4
GAP_S = 0.05  # kept free between two lines

HONORIFIC = re.compile(r"\b([A-Z][\w']+)-(?:kun|san|chan|sama|senpai|sensei|dono)\b")
NOT_NAMES = {"I", "I'm", "I'll", "I've", "I'd", "OK", "Okay", "Mr", "Mrs", "Ms", "Dr", "God", "Oh", "Hey", "TV"}

ASK = None  # tests replace it: (step, items, render, schema, **kw) -> (answer, provider)


def words(text: str) -> int:
    return len(re.findall(r"[\w'’-]+", text or ""))


def names_in(text: str, known: list[str] | tuple[str, ...] = ()) -> list[str]:
    """Names the line mentions: known names, words with an honorific, capitalised words inside a sentence."""
    out: list[str] = []
    for n in known:
        if n and re.search(rf"\b{re.escape(n)}\b", text, re.I) and n not in out:
            out.append(n)
    for m in HONORIFIC.finditer(text):
        if m[1] not in out:
            out.append(m[1])
    for sent in re.split(r"(?<=[.!?…])\s+|\n", text):
        toks = re.findall(r"[\w'’]+(?:-[\w'’]+)*", sent)
        for t in toks[1:]:  # the first word of a sentence is capitalised anyway
            base = t.split("-")[0]
            if base[:1].isupper() and len(base) >= 3 and base not in NOT_NAMES and not base.isupper() and base not in out:
                out.append(base)
    return out


def flags(sub: str, dub: str, known: list[str] | tuple[str, ...] = ()) -> list[str]:
    """What makes a dub line unclear compared to its source subtitle ([] = fine)."""
    if not dub or not sub:
        return []
    out = []
    sw, dw = words(sub), words(dub)
    if (sw >= MIN_SRC_WORDS and dw < MIN_KEEP * sw) or (sw >= 3 and dw <= 2):
        out.append("shortened")
    low = dub.lower()
    if any(not re.search(rf"\b{re.escape(n.lower())}\b", low) for n in names_in(sub, known)):
        out.append("name_lost")
    if "?" in sub and "?" not in dub:
        out.append("question_lost")
    return out


FLAG_TEXT = {"shortened": "lost most of the subtitle's words", "name_lost": "lost a name",
             "question_lost": "is no longer a question"}


# ---------------------------------------------------------------------- time a line really has
def available(lines: list[dict[str, Any]]) -> dict[int, dict[str, float]]:
    """Per line: the Japanese speech (target) plus the silence it may borrow before and after (up to BORROW_S each,
    never into another line's voice). {id: {"target", "before", "after", "available"}} in seconds."""
    def span(ln: dict) -> tuple[float, float]:
        a = ln.get("jp_start", ln.get("place", ln.get("start", 0.0)))
        b = ln.get("jp_end", ln.get("place_end", ln.get("end", a)))
        return float(a), float(b)

    order = sorted(lines, key=lambda l: span(l)[0])
    # a gap between two lines is shared: each may borrow half of it (minus GAP_S), so the two never meet
    share = [max(0.0, (span(order[k + 1])[0] - span(order[k])[1] - GAP_S) / 2) for k in range(len(order) - 1)]
    out: dict[int, dict[str, float]] = {}
    for k, ln in enumerate(order):
        a, b = span(ln)
        t = float(ln.get("target") or ln.get("duration") or max(0.0, b - a))
        before = min(BORROW_S, share[k - 1]) if k else BORROW_S
        after = min(BORROW_S, share[k]) if k + 1 < len(order) else BORROW_S
        out[ln["id"]] = {"target": round(t, 3), "before": round(before, 3), "after": round(after, 3),
                         "available": round(t + before + after, 3)}
    return out


# ---------------------------------------------------------------------- one batched rewrite
class _Rewrite(BaseModel):
    id: int
    dub_text: str


class _Rewrites(BaseModel):
    lines: list[_Rewrite]


PROMPT = """\
These English anime dub lines were shortened too much: they lost meaning, a name or a question. Rewrite each one as \
natural spoken English that keeps the subtitle's full meaning, who is addressed (names) and the emotion. Each line \
must make sense on its own. Never reduce a line to one or two words unless the subtitle is that short.

Each input has available_s: the time the voice has, including silence it may borrow before and after the line, and \
max_words for it (the voice may also speak up to 15% faster). Fit that time in this order: use the time; use \
contractions and shorter synonyms; only then trim filler words. Never drop the subject, verb or a name if that \
makes the line vague. Keep stammers ("Y-Yeah") and the tone. Return {"lines": [{"id", "dub_text"}]}, one per input.
"""


def payload(lines: list[dict[str, Any]], ids: list[int], known: list[str] | tuple[str, ...] = (),
            avail: dict[int, dict[str, float]] | None = None) -> list[dict[str, Any]]:
    from .adapt import MAX_WPS  # noqa: PLC0415

    avail = avail or available(lines)
    pos = {l["id"]: k for k, l in enumerate(lines)}
    out = []
    for i in ids:
        ln = lines[pos[i]]
        k = pos[i]
        av = avail.get(i, {}).get("available") or float(ln.get("target") or ln.get("duration") or 1.0)
        out.append({"id": i, "subtitle": ln["sub_text"], "current_dub": ln.get("dub_text", ""),
                    "problems": [FLAG_TEXT[f] for f in flags(ln["sub_text"], ln.get("dub_text", ""), known)],
                    "available_s": round(av, 2),
                    "max_words": max(words(ln["sub_text"]), round(av * MAX_WPS * TTS_SPEEDUP)),
                    "prev": lines[k - 1]["sub_text"] if k else None,
                    "next": lines[k + 1]["sub_text"] if k + 1 < len(lines) else None})
    return out


def flagged(lines: list[dict[str, Any]], known: list[str] | tuple[str, ...] = ()) -> dict[int, list[str]]:
    return {l["id"]: f for l in lines if not l.get("skip") and (f := flags(l["sub_text"], l.get("dub_text", ""), known))}


def rewrite(lines: list[dict[str, Any]], ids: list[int], known: list[str] | tuple[str, ...] = (),
            style: dict | None = None) -> tuple[dict[int, str], str | None]:
    """ONE request for all flagged lines ({} and no request when there are none). A rewrite is kept only when it is
    clearer than the current dub (fewer flags) and not empty. Returns ({id: new text}, model)."""
    if not ids:
        return {}, None
    from . import llm  # noqa: PLC0415
    from .core import style as st  # noqa: PLC0415

    items = payload(lines, ids, known)
    ask = ASK or llm.ask
    out, model = ask("word-range fixes", items, lambda p: "Lines:\n" + json.dumps(p, ensure_ascii=False, indent=1),
                     _Rewrites, system=st.system_prompt(PROMPT, style), temperature=0.3, rounds=1, out_per_item=40)
    by = {l["id"]: l for l in lines}
    got: dict[int, str] = {}
    for r in out.lines:
        ln = by.get(r.id)
        t = r.dub_text.strip()
        if ln is None or r.id not in ids or not t:
            continue
        if len(flags(ln["sub_text"], t, known)) < len(flags(ln["sub_text"], ln.get("dub_text", ""), known)):
            got[r.id] = t
    return got, model

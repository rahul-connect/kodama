"""The "English (AI dub)" subtitle track: what is actually spoken, when it is spoken."""

from __future__ import annotations

import re
from pathlib import Path

import pysubs2

from .subtitles import clean_text

DRAWING = re.compile(r"\\p[1-9]")


def spoken_span(ln: dict) -> tuple[float, float]:
    """Where the English line was placed, including a shortening at a pause in the mix."""
    if pl := ln.get("placed"):  # newer results: exactly where the mix put it
        return pl["start"], pl["start"] + pl["len"]
    a = ln["place"] if ln.get("place") is not None else ln["start"]
    n = ln.get("final_len") or (ln["end"] - ln["start"])
    for w in ln.get("warnings") or []:
        if m := re.match(r"shortened by (\d+) ms", w):
            n -= int(m[1]) / 1000
    return a, a + max(0.2, n)


def originals(sub_path: Path, start: float, duration: float) -> list[dict]:
    """Every event of the original subtitles in the window, clip-relative, text as written."""
    out: list[dict] = []
    for e in sorted(pysubs2.load(str(sub_path)).events, key=lambda e: (e.start, e.end)):
        a, b = e.start / 1000 - start, e.end / 1000 - start
        if e.is_comment or b <= 0 or a >= duration or DRAWING.search(e.text) or not clean_text(e.text):
            continue
        plain = e.plaintext.strip()
        # typeset signs and karaoke repeat the same text in many layers / frames
        prev = next((o for o in reversed(out[-40:]) if o["plain"] == plain and a <= o["end"] + 0.1), None)
        if prev:
            prev["end"] = max(prev["end"], b)
            continue
        out.append({"start": max(0.0, a), "end": min(duration, b), "text": e.text, "plain": plain})
    return out


def build(report: dict, sub_path: Path, dest: Path, offset: float = 0.0) -> dict[str, int]:
    """Dubbed lines: dub_text at its placement. Everything else (grunts, songs, signs, and
    all lines after the end of a partial dub): the original subtitle, unchanged."""
    lines = report["lines"]
    used: set[int] = set()
    ev: list[tuple[float, float, str]] = []
    count: dict = {"dubbed": 0, "original": 0, "changed": []}
    for o in originals(sub_path, report["start"], report["duration"]):
        mine = [l for l in lines if min(l["end"], o["end"]) - max(l["start"], o["start"]) > 0.5 * (l["end"] - l["start"])
                and clean_text(l["sub_text"]).lower() in clean_text(o["text"]).lower()]
        done = [l for l in mine if not l.get("pending")]
        used |= {l["id"] for l in mine}
        if not any(not l["skip"] for l in done):  # nothing of this event is dubbed
            ev.append((o["start"], o["end"], o["text"]))
            count["original"] += 1
            continue
        for l in mine:
            ev.append(_line(l, count))
    for l in lines:  # never lose a spoken line, whatever the subtitle file looks like
        if l["id"] not in used:
            ev.append(_line(l, count))
    subs = pysubs2.SSAFile()
    for a, b, t in sorted(ev):
        subs.append(pysubs2.SSAEvent(start=round((a + offset) * 1000), end=round((b + offset) * 1000), text=t))
    subs.save(str(dest), format_="srt")
    return count


def same_text(t: str) -> str:
    """For counting differences: line breaks and spacing don't make a different text."""
    return re.sub(r"\s+", " ", clean_text(t)).strip()


def summary(count: dict, report: dict, srt: Path, examples: int = 5) -> str:
    """How the AI dub track differs from the original subtitles, and whether the texts
    rewritten in Colab are really in it (checked in the written file)."""
    ch = count["changed"]
    out = [f"AI dub subtitles: {len(ch)} of {count['dubbed']} dubbed lines differ from the original English subtitles"]
    step = max(1, len(ch) // examples) if ch else 1
    out += [f'  #{i:<4} "{a}"\n     -> "{b}"' for i, a, b in ch[::step][:examples]]
    kept = [x for x in report.get("rewrites") or [] if x.get("kept")]
    inside = {same_text(e.plaintext) for e in pysubs2.load(str(srt))}
    ok = [x for x in kept if same_text(x["to"]) in inside]
    if kept:
        out.append(f"Colab rewrites in the AI track: {len(ok)} of {len(kept)}"
                   + "".join(f"\n  MISSING #{x['id']} {x['to']!r}" for x in kept if x not in ok))
    else:
        out.append("Colab rewrites in the AI track: none were made in this run"
                   + ("" if report.get("gemini_key") in (True, None) else " (no GEMINI_API_KEY in Colab)"))
    return "\n".join(out)


def _line(l: dict, count: dict[str, int]) -> tuple[float, float, str]:
    if l.get("pending") or l["skip"]:
        count["original"] += 1
        return l["start"], l["end"], l["sub_text"]
    count["dubbed"] += 1
    if same_text(l["dub_text"]) != same_text(l["sub_text"]):
        count["changed"].append((l["id"], l["sub_text"], l["dub_text"]))
    a, b = spoken_span(l)
    return a, b, l["dub_text"]

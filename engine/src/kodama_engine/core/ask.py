"""M7e part 2 "Ask Kodama": the user's request about the whole video and its series, turned into a PROPOSAL of
concrete changes by the language model, which can only use Kodama's fixed actions (TOOLS). Read actions (find_lines)
run here and their results go back to the model; every other action only becomes a proposed change. Nothing is saved:
the app adds the changes the user ticks to the Fixes tab, and nothing runs until "Apply fixes" (docs/API.md).

The model answers in JSON (works with every provider in the user's chain): {"reply", "calls": [{"tool", "args"}]}.
At most MAX_CALLS requests per user request; a request that needs more says so in `note`."""
from __future__ import annotations

import json
import re
from typing import Any

from pydantic import BaseModel, Field

from .. import llm
from ..adapt import target_s
from . import review, service
from . import style as stylemod

MAX_CALLS = 3  # LLM requests per user request
MAX_FOUND = 60  # lines one find_lines returns to the model
FULL_SCRIPT = 300  # up to this many lines the whole script goes into the first request
MAX_TEXT = 1000
ASK = None  # tests replace it: (step, items, render, schema, **kw) -> (answer, provider)

TOOLS = {
    "find_lines": "Find lines. args: from_s, to_s (video seconds), character, text (any of them). Returns the lines.",
    "edit_line": "Change what a line says. args: line (id), dub_text (natural spoken English that fits its time).",
    "set_character": "Say a line is spoken by another character (its voice changes). args: lines (ids), character.",
    "change_voice": "The user does not like a character's voice: offer other voices of that character from the "
                    "series. args: character.",
    "keep_original": "Keep the original Japanese voice (e.g. a song). args: lines (ids) OR from_s + to_s.",
    "set_pronunciation": "How the voice says a name, for the whole series. args: name (as listed), say (phonetic "
                         "spelling, e.g. 'Sen-doh').",
    "set_style": "The series' translation style. args: honorifics (drop|keep), register (casual|formal), "
                 "language (mild|strong) - only those to change.",
    "redo_range": "Dub a stretch again with a new take. args: from_s, to_s (video seconds), character (only their "
                  "lines, optional), emotion (wanted delivery in 1-3 words, optional).",
    "refuse": "The request is outside what Kodama can do. args: message (polite, one sentence), suggestion (the "
              "closest thing Kodama can do, or empty).",
}
ACTIONS = set(TOOLS) - {"find_lines", "refuse"}


class _Call(BaseModel):
    tool: str
    args: dict[str, Any] = Field(default_factory=dict)


class _Answer(BaseModel):
    reply: str = ""
    calls: list[_Call] = Field(default_factory=list)


SYSTEM = """You are Kodama, the assistant inside an app that dubs anime into English with AI voices. The user is
watching one dubbed episode and asks for changes in their own words. You can ONLY use these actions (tools):
{tools}
Rules:
- Answer only with JSON: {{"reply": "<one or two short, friendly sentences>", "calls": [{{"tool": "...",
  "args": {{...}}}}]}}.
- Understand the whole episode: use the characters, chapters and times given; a time in the request is roughly when
  something plays (video time). When you need lines you were not shown, call find_lines; its results come back to
  you and you can then act on them. Do not call find_lines for lines you already have.
- Every change is only a proposal: the user decides. Propose exactly what was asked, nothing more.
- For a mood or delivery problem over a stretch ("too calm in the fight") use redo_range with the character and the
  emotion. For "redo everything after 15:00" use redo_range up to the end of the episode.
- A line spoken by the wrong character ("line 7 is Kamogawa, not Takamura", "that's Ippo talking at 3:10") is
  set_character with that line and the right character.
- A name said wrong in the whole episode is set_pronunciation (names are listed with how the voice says them now).
- Anything else (adding or removing scenes, changing music or sound effects, downloading episodes, other videos,
  general chat or questions unrelated to this dub) is out of scope: call refuse with a polite message and the
  closest thing you can do.
"""


def _clock(s: float) -> str:
    s = max(0, int(round(s)))
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def _ask():
    return ASK or llm.ask


class _Video:
    """The episode as the model sees it: lines in video time, characters, names, chapters, the series' style."""

    def __init__(self, j):
        self.j = j
        info = service.lines(j)
        self.info = info
        m = review.media(j) if j.output else None
        self.off = float((m or {}).get("line_offset_s") or 0.0)
        self.duration = float((m or {}).get("duration_s") or 0.0) or (max((r["end"] for r in info["lines"]), default=0) + self.off)
        self.chapters = (m or {}).get("chapters") or []
        self.rows = info["lines"]
        self.by_id = {r["id"]: r for r in self.rows}
        self.names = review.names(j, self.rows)["names"]
        ser = (info.get("series") or {}).get("name")
        self.series = ser
        self.style = stylemod.get(ser) if ser else dict(stylemod.DEFAULT)
        try:
            jl = json.loads((service.clip_dir(j) / "job" / "lines.json").read_text())["lines"]
            self.targets = {x["id"]: target_s(x) for x in jl}
        except (OSError, ValueError, KeyError):
            self.targets = {}

    def t(self, r: dict) -> tuple[float, float]:
        return r["start"] + self.off, r["end"] + self.off

    def row(self, r: dict) -> str:
        a, b = self.t(r)
        return (f"#{r['id']} [{_clock(a)}-{_clock(b)}] {r['character'] or '?'}"
                f"{' (original voice kept)' if r['skip'] else ''}: \"{r['dub_text']}\"")

    def summary(self) -> str:
        chars = {}
        for r in self.rows:
            c = r["character"] or "?"
            a, _ = self.t(r)
            n, first, last = chars.get(c, (0, a, a))
            chars[c] = (n + 1, min(first, a), max(last, a))
        cl = "; ".join(f"{c}: {n} lines, {_clock(f)}-{_clock(l)}" for c, (n, f, l) in sorted(chars.items(), key=lambda x: -x[1][0]))
        ch = "; ".join(f"{c.get('title')} {_clock(c.get('start_s') or 0)}" for c in self.chapters) or "none"
        names = ", ".join(f"{n['name']} = {n['say']}" for n in self.names) or "none"
        st = self.style
        return (f"Series: {self.series or 'unknown'}. Episode length {_clock(self.duration)}, {len(self.rows)} lines.\n"
                f"Characters: {cl}\nChapters: {ch}\nNames (how the voice says them): {names}\n"
                f"Translation style: honorifics {st['honorifics']}, {st['register']}, {st['language']} language.")

    def find(self, args: dict) -> list[dict]:
        a = _num(args.get("from_s"))
        b = _num(args.get("to_s"))
        ch = (args.get("character") or "").strip().lower()
        tx = (args.get("text") or "").strip().lower()
        out = []
        for r in self.rows:
            s, e = self.t(r)
            if a is not None and e < a or b is not None and s > b:
                continue
            if ch and (r["character"] or "").lower() != ch:
                continue
            if tx and tx not in (r["dub_text"] + " " + r["sub_text"]).lower():
                continue
            out.append(r)
        return out

    def in_range(self, a: float | None, b: float | None, character: str | None = None) -> list[dict]:
        return self.find({"from_s": a, "to_s": b, "character": character})


def _num(v) -> float | None:
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    if isinstance(v, str):
        m = re.fullmatch(r"\s*(?:(\d+):)?(\d+):(\d{1,2}(?:\.\d+)?)\s*", v)
        if m:
            return float(m[1] or 0) * 3600 + float(m[2]) * 60 + float(m[3])
        try:
            return float(v)
        except ValueError:
            return None
    return None


def _ids(v, video: _Video) -> list[int]:
    out = []
    for x in v if isinstance(v, list) else [v]:
        try:
            i = int(x)
        except (TypeError, ValueError):
            continue
        if i in video.by_id and i not in out:
            out.append(i)
    return out


def _span(video: _Video, ids: list[int]) -> str:
    rs = [video.by_id[i] for i in ids]
    a = min(video.t(r)[0] for r in rs)
    b = max(video.t(r)[1] for r in rs)
    return f"{_clock(a)}-{_clock(b)}"


def _proposal(video: _Video, call: _Call, notes: list[str]) -> dict | None:
    """One action call → one proposed change (validated), or None with a note."""
    a, t = call.args, call.tool
    if t == "edit_line":
        ids = _ids(a.get("line"), video)
        text = (a.get("dub_text") or "").strip()
        if not ids or not text:
            return None
        r = video.by_id[ids[0]]
        if text == r["dub_text"]:
            return None
        return {"type": "lines", "lines": ids, "change": {"dub_text": text[:300]},
                "label": f"#{r['id']} {r['character'] or ''}: \"{text[:300]}\"".replace("  ", " ")}
    if t == "set_character":
        ids = _ids(a.get("lines"), video)
        ch = (a.get("character") or "").strip()
        known = {c.lower(): c for c in video.info["characters"]}
        if not ids or not ch:
            return None
        ch = known.get(ch.lower(), ch)[:60]
        ids = [i for i in ids if video.by_id[i]["character"] != ch]
        if not ids:
            return None
        return {"type": "lines", "lines": ids, "change": {"character": ch},
                "label": f"{len(ids)} line{'s' if len(ids) > 1 else ''} ({_span(video, ids)}) spoken by {ch}"}
    if t == "keep_original":
        ids = _ids(a.get("lines"), video) if a.get("lines") else [
            r["id"] for r in video.in_range(_num(a.get("from_s")), _num(a.get("to_s")))]
        ids = [i for i in ids if not video.by_id[i]["skip"]]
        if not ids:
            notes.append("Those lines already keep the original voice." if a else "")
            return None
        return {"type": "lines", "lines": ids, "change": {"skip": True},
                "label": f"Keep the original voice for {len(ids)} line{'s' if len(ids) > 1 else ''} ({_span(video, ids)})"}
    if t == "redo_range":
        fa, fb = _num(a.get("from_s")), _num(a.get("to_s"))
        if fa is None and fb is None:
            return None
        ch = (a.get("character") or "").strip() or None
        rows = [r for r in video.in_range(fa, fb if fb is not None else video.duration, ch) if not r["skip"]]
        if not rows:
            notes.append(f"No dubbed lines{' of ' + ch if ch else ''} in that stretch.")
            return None
        emo = (a.get("emotion") or "").strip()[:40]
        change: dict = {"new_take": True}
        if emo:
            change |= {"emotion": emo, "stronger_emotion": True}
        ids = [r["id"] for r in rows]
        who = f" of {ch}" if ch else ""
        return {"type": "lines", "lines": ids, "change": change,
                "label": f"Re-do {len(ids)} line{'s' if len(ids) > 1 else ''}{who} ({_span(video, ids)})"
                         + (f", sounding {emo}" if emo else "")}
    if t == "set_pronunciation":
        n = next((x for x in video.names if (a.get("name") or "").strip().lower() == x["name"].lower()), None)
        say = (a.get("say") or "").strip()[:60]
        if not n:
            notes.append(f"\"{a.get('name')}\" is not one of the names in this episode." if a.get("name") else "")
            return None
        if not say or say == n["say"]:
            return None
        return {"type": "name", "name": n["name"], "say": say, "lines": n["lines"],
                "label": f"Say \"{n['name']}\" as \"{say}\" (whole series)"}
    if t == "set_style":
        ch = {k: v for k, v in a.items() if k in stylemod.CHOICES and v in stylemod.CHOICES[k]}
        new = {**video.style, **ch}
        if not ch or new == video.style:
            return None
        ids = stylemod.affected(video.rows, video.style, new)
        words = {"keep": "keep honorifics", "drop": "drop honorifics", "casual": "casual English",
                 "formal": "formal English", "mild": "mild language", "strong": "strong language"}
        return {"type": "style", "style": new, "lines": ids, "series": video.series,
                "label": "Translation style: " + ", ".join(words[v] for v in ch.values())
                         + f" (whole series; {len(ids)} line{'s' if len(ids) != 1 else ''} here)"}
    if t == "change_voice":
        ch = (a.get("character") or "").strip()
        known = {c.lower(): c for c in video.info["characters"]}
        if ch.lower() not in known:
            notes.append(f"There is no character \"{ch}\" in this episode." if ch else "")
            return None
        ch = known[ch.lower()]
        ids = [r["id"] for r in video.rows if r["character"] == ch and not r["skip"]]
        return {"type": "voice", "character": ch, "lines": ids,
                "label": f"Choose another voice for {ch} (whole series; {len(ids)} lines here)"}
    return None


_SPEAKER_FIX = re.compile(
    r"^\s*(?:line\s*#?|#)(\d+)\s+(?:is|should be|is spoken by|is said by)\s+([A-Za-z][\w' .-]{0,40}?)"
    r"(?:\s*,?\s*(?:not|instead of)\s+([A-Za-z][\w' .-]{0,40}?))?\s*[.!]?\s*$", re.I)


def _speaker_fix(video: _Video, text: str) -> dict | None:
    """A request that only says who speaks a line ("line 7 is Kamogawa, not Takamura") → a set_character proposal."""
    m = _SPEAKER_FIX.match(text)
    if not m:
        return None
    return _proposal(video, _Call(tool="set_character", args={"lines": [int(m[1])], "character": m[2].strip()}), [])


def ask(j, text: str, range_s: list | None = None, at_s: float | None = None, allow_lower: bool = False,
        estimate=None) -> dict:
    """POST /v1/jobs/{id}/ask. `estimate(line_ids)` gives the re-dub estimate (needs the store)."""
    text = (text or "").strip() if isinstance(text, str) else ""
    if not text or len(text) > MAX_TEXT:
        raise service.BadRequest("bad_request", f"Ask in a sentence or two (up to {MAX_TEXT} characters).",
                                 "For example: \"Takamura sounds too calm in the fight\".")
    video = _Video(j)
    if direct := _speaker_fix(video, text):  # "line 7 is Kamogawa, not Takamura": no model needed
        ids = direct["lines"]
        return {"reply": f"Line {ids[0]} will be spoken by {direct['change']['character']}.",
                "proposal": [{"id": 0, **direct}], "estimate": estimate(ids) if estimate else None, "note": "",
                "refused": None, "provider": None, "calls": 0, "best_unavailable": None}
    lo, hi = (_num(range_s[0]), _num(range_s[1])) if isinstance(range_s, list) and len(range_s) == 2 else (None, None)
    head = video.summary()
    if lo is not None:
        head += f"\nThe user picked {_clock(lo)}-{_clock(hi if hi is not None else lo)} in the player."
    if at_s is not None:
        head += f"\nThe player is at {_clock(at_s)}."
    shown: set[int] = set()
    first = video.rows if len(video.rows) <= FULL_SCRIPT else (
        video.in_range(lo - 5, (hi if hi is not None else lo) + 5) if lo is not None else [])
    context = [f"Script:\n" + "\n".join(video.row(r) for r in first)] if first else \
        ["(The script is long: use find_lines to see the lines you need.)"]
    shown |= {r["id"] for r in first}
    tools = "\n".join(f"- {k}: {v}" for k, v in TOOLS.items())
    system = SYSTEM.format(tools=tools)
    proposal: list[dict] = []
    notes: list[str] = []
    refused: dict | None = None
    reply, prov, calls_used, too_big, blocked = "", None, 0, False, []
    while calls_used < MAX_CALLS:
        def render(_items: list, _ctx=list(context)) -> str:
            return f"{head}\n\n" + "\n\n".join(_ctx) + f"\n\nThe user asks: {text}"

        try:
            out, prov = _ask()("ask kodama", [text], render, _Answer, list_field="calls", system=system,
                               temperature=0.2, out_per_item=600, allow_lower=allow_lower)
        except llm.AllFailed as e:  # name the real reasons, not "busy"
            why = "; ".join(e.reasons) or "no language model answered"
            raise service.Unavailable("llm_unavailable", f"Kodama couldn't ask a language model: {why}.",
                                      "Try again in a little while, or add another provider in Settings → AI "
                                      "services.") from None
        except llm.BestUnavailable as e:
            return {"reply": "", "proposal": [], "estimate": None, "note": "", "refused": None, "provider": None,
                    "calls": calls_used, "best_unavailable": e.info}
        except RuntimeError as e:
            raise service.Unavailable("llm_unavailable", f"No language model answered ({str(e)[:160]}).",
                                      "Check the language models in Settings, or try again in a minute.") from None
        calls_used += 1
        reply = out.reply.strip()[:400] or reply
        finds = []
        for c in out.calls:
            if c.tool == "find_lines":
                finds.append(c)
            elif c.tool == "refuse":
                refused = {"message": str(c.args.get("message") or "Kodama can't do that.")[:300],
                           "suggestion": str(c.args.get("suggestion") or "")[:300]}
            elif c.tool in ACTIONS:
                p = _proposal(video, c, notes)
                if p and p not in proposal:
                    proposal.append(p)
            else:
                blocked.append(c.tool)  # not one of Kodama's actions: never run
        if not finds or refused:
            break
        found = []
        for c in finds:
            rows = [r for r in video.find(c.args) if r["id"] not in shown][:MAX_FOUND]
            shown |= {r["id"] for r in rows}
            found.append(f"find_lines {json.dumps(c.args, ensure_ascii=False)} →\n"
                         + ("\n".join(video.row(r) for r in rows) or "(no lines)"))
        context = [*context, *found, "Now act on these lines (or refuse); do not repeat earlier changes."]
        if calls_used >= MAX_CALLS:
            too_big = True
    if too_big:
        notes.append(f"That was a big request: Kodama stopped after {MAX_CALLS} steps. "
                     "Ask about one character or one stretch at a time for the rest.")
    if blocked:
        notes.append("Some of it is not something Kodama can do here.")
    ids = sorted({i for p in proposal if p["type"] in ("lines", "style") for i in p["lines"]})
    est = estimate(ids) if (estimate and ids) else None
    if not proposal and not refused and not notes:
        notes.append("No change found in that. Name the character, the time or the words.")
    return {"reply": reply, "proposal": [{"id": k, **p} for k, p in enumerate(proposal)], "estimate": est,
            "note": " ".join(n for n in notes if n), "refused": refused, "provider": prov, "calls": calls_used,
            "best_unavailable": None}

"""Settle "voice does not match the character" lines automatically (no listening needed).

The Colab worker flags lines whose voice is far from Gemini's character and close to
another character's voice (report.json -> speaker_disagreements, with both similarities).
Each flagged line is decided once, by the first rule that applies:

  audio   strong audio evidence: similarity to the other character >= 0.45, to Gemini's
          character <= 0.25, and a margin >= 0.30 -> the audio's character
  gemini  weak or close evidence: other similarity < 0.40 or margin < 0.15 -> Gemini's
  judge   anything in between, or an "audio" result that a strong text clue contradicts
          (the speaker would be addressing themselves by name, or the line uses an honorific
          form like "Takamura-san" that Gemini's character says more often than the audio's): one Gemini "judge" call per batch with the dialogue around
          each line, both guesses, the scores and text clues -> its answer (cached;
          one attempt per model, never repeated)

Decisions are stored in work/clips/<clip>/speaker_decisions.json and keep applying on later
runs (a line that moved no longer gets flagged, and must not move back). A manual
"character" override (overrides.json, `uv run speakers`) always wins.
"""

from __future__ import annotations

import hashlib
import json
import re
from collections import Counter
from pathlib import Path

from pydantic import BaseModel, Field

from . import characters
from . import llm

STRONG_AUDIO, WEAK_GEMINI, STRONG_MARGIN = 0.45, 0.25, 0.30
WEAK_AUDIO, CLOSE_MARGIN = 0.40, 0.15
JUDGE_BATCH = 30
CONTEXT_BEFORE, CONTEXT_AFTER = 4, 2


class Verdict(BaseModel):
    id: int
    character: str = Field(description="Final speaker: exactly one name from the cast list.")
    clue: str = Field(description="The deciding clue in a few words (e.g. 'calls Takamura -san: Ippo's habit').")


class Verdicts(BaseModel):
    lines: list[Verdict]


JUDGE_PROMPT = """\
You are checking speaker labels in the anime "{series}". For each line below, two guesses \
disagree: a text-based guess and a voice-match guess (cosine similarity of the line's voice \
to each character's voice; 1.0 = same voice, below 0.25 = a different person). Decide who \
actually says the line. Use the dialogue around it and text clues: honorifics (who calls \
whom -san/-kun/-senpai or by bare name), who is being addressed (nobody addresses \
themselves by name), self-references, speaking style (a coach lecturing, an announcer \
commentating), and whether the line continues the previous speaker's sentence. Prefer the \
voice-match guess unless the text clearly contradicts it. Answer with a name from the cast.

Cast: {cast}

{cases}
"""


def rule(d: dict) -> str:
    s, a = d.get("similarity") or 0.0, d.get("sounds_like_similarity") or 0.0
    if not d.get("sounds_like"):
        return "gemini"
    if a >= STRONG_AUDIO and s <= WEAK_GEMINI and a - s >= STRONG_MARGIN:
        return "audio"
    if a < WEAK_AUDIO or a - s < CLOSE_MARGIN:
        return "gemini"
    return "judge"


HONORIFIC = re.compile(r"\b([A-Z][a-z]+)-(san|kun|chan|sama|senpai|sensei|dono)\b")
MIN_HABIT = 2  # an honorific counts as a character's habit after 2 lines


def honorific_use(lines: list[dict], doubtful: set[int]) -> Counter:
    """(form, character) -> lines, e.g. ('Takamura-san', 'Ippo') -> 2. Only lines whose
    speaker is not in doubt."""
    c: Counter = Counter()
    for l in lines:
        if l.get("skip") or l["id"] in doubtful or not l.get("character"):
            continue
        for n, h in HONORIFIC.findall(l["sub_text"]):
            c[(f"{n}-{h}", l["character"])] += 1
    return c


def text_conflict(line: dict, gemini: str, audio: str, use: Counter) -> str | None:
    """A strong text clue against giving this line to `audio`, or None."""
    text = line["sub_text"]
    for part in audio.split():
        if len(part) > 2 and re.search(rf"\b{re.escape(part)}\b(?!'s)", text):
            return f"the line says '{part}': {audio} would be addressing themselves by name"
    for n, h in HONORIFIC.findall(text):
        form = f"{n}-{h}"
        g, a = use[(form, gemini)], use[(form, audio)]
        if g >= MIN_HABIT and a < g:
            return f"'{form}' is said by {gemini} in {g} other line(s), by {audio} in {a}"
    return None


def _case(lines: list[dict], by_id: dict, d: dict, labels: dict[int, str]) -> str:
    i = [l["id"] for l in lines].index(d["line"])
    ctx = []
    for l in lines[max(0, i - CONTEXT_BEFORE) : i + CONTEXT_AFTER + 1]:
        mark = ">>" if l["id"] == d["line"] else "  "
        ctx.append(f"{mark} #{l['id']} [{labels.get(l['id'], l.get('character') or '?')}] {l['sub_text']}")
    return (f"Line #{d['line']}: \"{by_id[d['line']]['sub_text']}\"\n"
            f"  text-based guess: {d['character']} (voice similarity {d.get('similarity', 0):.2f})\n"
            f"  voice-match guess: {d['sounds_like']} (voice similarity {d.get('sounds_like_similarity', 0):.2f})\n"
            + (f"  text clue against the voice-match guess: {d['text_clue']}\n" if d.get("text_clue") else "") +
            "  dialogue:\n    " + "\n    ".join(ctx))


def judge(cases: list[dict], lines: list[dict], series: str, cast: list[str], cache_dir: Path,
          labels: dict[int, str], redo_weak: bool = False) -> dict[int, dict]:
    """One Gemini call per batch; {line id: {character, clue, model}}. Cached by prompt."""
    by_id = {l["id"]: l for l in lines}
    out: dict[int, dict] = {}
    for k in range(0, len(cases), JUDGE_BATCH):
        batch = cases[k : k + JUDGE_BATCH]
        prompt = JUDGE_PROMPT.format(series=series, cast=", ".join(cast),
                                     cases="\n\n".join(_case(lines, by_id, d, labels) for d in batch))
        cache = cache_dir / f"speaker_judge_{hashlib.sha256(prompt.encode()).hexdigest()[:16]}.json"
        data = json.loads(cache.read_text()) if cache.exists() else None
        if data and redo_weak and characters.is_weak(data["model"]):
            data = None
        if data is None:
            render = lambda part: JUDGE_PROMPT.format(  # noqa: E731
                series=series, cast=", ".join(cast), cases="\n\n".join(_case(lines, by_id, d, labels) for d in part))
            try:  # one pass through the providers, no retry rounds
                v, m = llm.ask("speaker judge", batch, render, Verdicts, rounds=1, out_per_item=50)
                data = {"model": m, "lines": [x.model_dump() for x in v.lines]}
                cache.write_text(json.dumps(data, ensure_ascii=False, indent=2))
            except RuntimeError as e:
                print(f"  {e}")
        for x in (data or {}).get("lines", []):
            out[x["id"]] = {"character": x["character"].strip(), "clue": x.get("clue", ""), "model": data["model"]}
    return out


def resolve(lines: list[dict], prev: dict, cdir: Path, cache_dir: Path, series: str, redo_weak: bool = False) -> list[dict]:
    """Decide new flagged lines, then apply every stored decision. Returns the decision log."""
    path = cdir / "speaker_decisions.json"
    store: dict[str, dict] = json.loads(path.read_text()) if path.exists() else {}
    by_id = {l["id"]: l for l in lines}
    cast = sorted({l["character"] for l in lines if not l.get("skip") and l.get("character")
                   and l["character"] != "unknown"})
    doubtful = {d.get("line") for d in prev.get("speaker_disagreements") or []} | {int(k) for k in store}
    use = honorific_use(lines, doubtful)
    new = []
    for key, s in list(store.items()):  # an audio decision made before the text-clue check existed
        ln = by_id.get(int(key))
        if s["rule"] == "audio" and ln and ln["sub_text"] == s["sub_text"] and \
                (clue := text_conflict(ln, s["gemini"], s["audio"], use)):
            del store[key]
            new.append({"line": int(key), "character": s["gemini"], "similarity": s["gemini_similarity"],
                        "sounds_like": s["audio"], "sounds_like_similarity": s["audio_similarity"],
                        "rule": "judge", "text_clue": clue, "audio_rule_overruled": True})
    for d in prev.get("speaker_disagreements") or []:
        if "character" not in d or "sounds_like" not in d:  # an older worker's format (group-level notes)
            continue
        ln = by_id.get(d.get("line"))
        old = store.get(str(d.get("line")))
        weak = old and old.get("judge_model") and characters.is_weak(old["judge_model"])
        if ln is None or ln.get("skip") or ln.get("character_confidence") == "subtitles" or (old and old["sub_text"] == ln["sub_text"] and not (redo_weak and weak)):
            continue
        if any(x["line"] == d["line"] for x in new):
            continue
        d = {**d, "rule": rule(d)}
        if d["rule"] == "audio" and (clue := text_conflict(ln, d["character"], d["sounds_like"], use)):
            d.update(rule="judge", text_clue=clue, audio_rule_overruled=True)
        new.append(d)
    # the judge sees the dialogue with every other decision already applied (a line that
    # "continues the previous speaker" must see who that speaker now is)
    labels = {int(k): v["final"] for k, v in store.items() if by_id.get(int(k), {}).get("sub_text") == v["sub_text"]}
    labels |= {d["line"]: d["sounds_like"] for d in new if d["rule"] == "audio"}
    labels |= {l["id"]: l["character"] for l in lines if l.get("character_confidence") in ("manual", "subtitles")}
    verdicts = judge([d for d in new if d["rule"] == "judge"], lines, series, cast, cache_dir, labels, redo_weak) if any(
        d["rule"] == "judge" for d in new) else {}
    for d in new:
        final, clue = d["character"], ""
        if d["rule"] == "audio":
            final = d["sounds_like"]
        elif d["rule"] == "judge":
            v = verdicts.get(d["line"])
            if v is None:
                d["rule"] = "judge-unanswered"  # keep Gemini's guess; decided again next run
            else:
                final = next((c for c in [d["character"], d["sounds_like"], *cast] if c.lower() == v["character"].lower()),
                             d["character"])
                clue = v["clue"]
        if d["rule"] == "judge-unanswered":
            continue
        store[str(d["line"])] = {"line": d["line"], **({"judge_model": verdicts[d["line"]]["model"]} if d["rule"] == "judge" else {}), "sub_text": by_id[d["line"]]["sub_text"], "gemini": d["character"],
                                 "gemini_similarity": d.get("similarity"), "audio": d.get("sounds_like"),
                                 "audio_similarity": d.get("sounds_like_similarity"), "rule": d["rule"],
                                 "final": final, **({"clue": clue} if clue else {}),
                                 **({"text_clue": d["text_clue"]} if d.get("text_clue") else {})}
    path.write_text(json.dumps(store, ensure_ascii=False, indent=2) + "\n")

    log = []
    for key, s in sorted(store.items(), key=lambda kv: int(kv[0])):
        ln = by_id.get(int(key))
        if ln is None or ln["sub_text"] != s["sub_text"] or ln.get("skip"):
            continue
        entry = dict(s)
        if ln.get("character_confidence") == "manual":
            entry.update(applied=ln["character"], note="manual override wins")
        elif ln.get("character_confidence") == "subtitles":
            entry.update(applied=ln["character"], note="the subtitle file names the speaker")
        else:
            ln["character"] = s["final"]
            if s["final"] != s["gemini"]:
                ln["character_confidence"] = f"auto ({s['rule']})"
            entry["applied"] = s["final"]
        log.append(entry)
    return log


def summary(log: list[dict]) -> list[str]:
    counts: dict[str, list[int]] = {}
    for e in log:
        c = counts.setdefault(e["rule"], [0, 0])
        c[0] += 1
        c[1] += int(e["applied"] != e["gemini"])
    names = {"audio": "strong audio evidence -> audio's character", "gemini": "weak/close evidence -> Gemini's character",
             "judge": "unclear -> Gemini judge with dialogue context"}
    return [f"{names.get(r, r)}: {n} line(s), {ch} changed" for r, (n, ch) in counts.items()]

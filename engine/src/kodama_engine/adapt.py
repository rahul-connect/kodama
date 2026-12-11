"""Gemini dub-script adaptation (one batched, structured-JSON call per chunk)."""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
import sys
from pathlib import Path
from typing import Any

from dotenv import load_dotenv
from google import genai
from google.genai import types
from pydantic import BaseModel, Field
from .paths import DATA_ROOT

DEFAULT_MODEL = "gemini-3.8-flash"
# Tried in order if the main model is overloaded (503) or rate-limited (429).
FALLBACK_MODELS = ("gemini-3.7-flash", "gemini-3.5-flash", "gemini-3.5-flash-lite")
CHUNK_SIZE = 90  # lines per request
EXHAUSTED: set[str] = set()  # models that answered 429 in this run: not asked again


class DubLine(BaseModel):
    id: int
    dub_text: str = Field(description="Natural spoken English for the dub ('' if skip).")
    skip: bool = Field(description="True for non-verbal/untranslatable lines (grunts, screams, 'Ehh?!').")
    emotion_hint: str = Field(description="Short delivery hint, e.g. 'angry shouting'.")


class DubScript(BaseModel):
    lines: list[DubLine]


MAX_WPS = 3.2  # fastest comfortable dub rate (words per second of Japanese speech)
MIN_WPS = 2.0  # slower than this and the English leaves the Japanese mouth flapping

SYSTEM_PROMPT = """\
You are an anime dub script adapter. You get English subtitle lines (translated \
from Japanese) and, for each, target_s: how long the Japanese actor actually speaks \
(measured from the audio, not the subtitle), and available_s: the time the voice \
really has, including silence it may borrow before and after the line. Rewrite each \
one as a line an English voice actor would say in a professional dub.

Rules:
- MEANING AND NATURAL ENGLISH COME FIRST. Keep the full meaning, who is addressed \
(names) and the emotion. Each line must sound like natural spoken English on its own. \
Never reduce a line to one or two words unless the subtitle is that short \
("You heading home, Haru?" must not become "Home?").
- STAY CLOSE TO THE SUBTITLE. When subtitle_fits is true, its wording already fits: use \
it almost verbatim (you may only drop honorifics and fix something unspeakable). Do \
not paraphrase, simplify or embellish it.
- Timing is fitted with time, not by cutting words. Each input has min_words and \
max_words for its available_s (the voice may also speak up to 15% faster): dub_text \
must have between min_words and max_words words (a hyphenated stammer like "I-I" \
counts as one word).
  * Too long, in this order: use the available time (max_words already counts it); \
use contractions and shorter synonyms; only then trim filler words. Never drop the \
subject, verb or a name if that makes the line vague.
  * Too short: the Japanese speech is longer than the subtitle suggests — expand \
naturally with what the speaker would plausibly say (a name, "you know", a \
repetition, a softener, an exclamation). Never invent new plot information.
- Keep stammers and hesitations exactly as written ("I-I", "G-Good", "U-Um") — \
they are acting. When a line has one, emotion_hint must say so (e.g. "flustered, \
stammering", "nervous, hesitant").
- Keep character names. Drop Japanese honorifics (-kun, -san, -senpai...) unless \
they carry real meaning in context.
- skip=true ONLY for lines that are purely non-verbal or untranslatable \
interjections (grunts, screams, gasps, "Ehh?!", "Huh?!", "Whoa!" alone, "U-Um…" \
alone). Those keep the original Japanese audio. For skip lines set dub_text to "".
- Consecutive lines may be two speakers answering each other (see prev/next); \
each output line is spoken by one person.
- emotion_hint: 2-4 words describing delivery (e.g. "nervous, polite", "cocky \
laughing", "cold, threatening").
- Return exactly one output per input id, same ids, same order.
"""

REPAIR_PROMPT = """\
These dub lines don't fit the time the voice has (available_s, which includes silence \
it may borrow before and after the line). Rewrite each so it has between min_words and \
max_words words (hyphenated stammers count as one word). "problem" says whether it is \
too long or too short. When too long: contractions and shorter synonyms first, then \
filler; keep the full meaning, names and the question, never just one or two words. \
When too short, expand naturally (name, softener, repetition, exclamation) without new \
plot information. Stay as close to the subtitle wording as possible: if the subtitle itself \
is inside the range, use it almost verbatim. Keep the meaning, any stammer and the \
emotion. Same JSON format; keep \
skip=false and keep or refine emotion_hint.
"""


def word_count(text: str) -> int:
    return len(re.findall(r"[\w'’-]+", text))


def target_s(ln: dict[str, Any]) -> float:
    """Japanese voiced duration (from VAD in prepare), falling back to the subtitle slot."""
    return float(ln.get("target") or ln["duration"])


def word_budget(ln: dict[str, Any]) -> tuple[int, int]:
    """(min, max) words. The maximum counts the time the line may borrow (`avail_s`, clarity.available) and a voice up
    to 15 % faster; the minimum never lets a line shrink to one or two words when the subtitle is longer (a source of
    4+ words keeps 60 % of them)."""
    from .clarity import MIN_KEEP, MIN_SRC_WORDS, TTS_SPEEDUP  # noqa: PLC0415

    t = target_s(ln)
    lo = max(1, int(t * MIN_WPS))
    hi = max(1, round(float(ln["avail_s"]) * MAX_WPS * TTS_SPEEDUP)) if ln.get("avail_s") else max(1, round(t * MAX_WPS))
    src = word_count(ln.get("sub_text") or "")
    floor = min(src, 3)
    if src >= MIN_SRC_WORDS:
        floor = max(floor, math.ceil(MIN_KEEP * src))
    lo = max(lo, floor)
    return lo, max(hi, lo)


def far_off(ln: dict[str, Any], text: str) -> bool:
    """Outside the word range by more than one word. Off by one is left alone: the GPU worker fits each line to the
    real English speech anyway, and asking Gemini again for it would cost a request on most clips."""
    lo, hi = word_budget(ln)
    n = word_count(text)
    return n > hi + 1 or n < lo - 1


def budget_problem(ln: dict[str, Any], text: str) -> str | None:
    lo, hi = word_budget(ln)
    n = word_count(text)
    return "too long" if n > hi else "too short" if n < lo else None


def _client() -> genai.Client:
    load_dotenv(DATA_ROOT / ".env")
    key = os.environ.get("GEMINI_API_KEY")
    if not key:
        sys.exit("GEMINI_API_KEY missing. Put GEMINI_API_KEY=... in .env")
    return genai.Client(api_key=key, http_options=types.HttpOptions(timeout=240_000))


def model_name() -> str:
    load_dotenv(DATA_ROOT / ".env")
    return os.environ.get("GEMINI_MODEL", DEFAULT_MODEL)


def _build_payload(lines: list[dict[str, Any]], chunk: list[dict[str, Any]]) -> list[dict[str, Any]]:
    index = {ln["id"]: i for i, ln in enumerate(lines)}
    out = []
    for ln in chunk:
        i = index[ln["id"]]
        out.append(
            {
                "id": ln["id"],
                "target_s": round(target_s(ln), 2),
                "available_s": round(float(ln.get("avail_s") or target_s(ln)), 2),
                "min_words": word_budget(ln)[0],
                "max_words": word_budget(ln)[1],
                "subtitle_fits": budget_problem(ln, ln["sub_text"]) is None,
                "text": ln["sub_text"],
                "prev": lines[i - 1]["sub_text"] if i > 0 else None,
                "next": lines[i + 1]["sub_text"] if i + 1 < len(lines) else None,
            }
        )
    return out


def _call(client: genai.Client | None, model: str, payload: list[dict[str, Any]],
          system: str = SYSTEM_PROMPT, style: dict | None = None) -> tuple[DubScript, str]:
    """Dub-script (or word-range fix) request through the shared provider chain
    (Gemini best -> Gemini second -> Groq -> flash-lite, see llm.py)."""
    from . import llm  # noqa: PLC0415  (llm imports this module)

    from .core import style as st  # noqa: PLC0415

    step = "word-range fixes" if system is REPAIR_PROMPT else "dub script"
    try:
        script, m = llm.ask(step, payload, lambda p: "Lines:\n" + json.dumps(p, ensure_ascii=False, indent=1),
                            DubScript, system=st.system_prompt(system, style), temperature=0.4, rounds=3, out_per_item=50)
    except llm.BestUnavailable:
        raise
    except RuntimeError as e:
        raise RuntimeError(f"Gemini adaptation failed: {e}") from e
    return script, m


def _digest(lines: list[dict[str, Any]], style: dict | None = None) -> str:
    from .core import style as st  # noqa: PLC0415

    key_src = json.dumps(  # the default style keeps the old prompt, so earlier caches stay valid
        {"model": model_name(), "prompt": st.system_prompt(SYSTEM_PROMPT, style) + REPAIR_PROMPT,
         "lines": [(l["id"], l["sub_text"], round(target_s(l), 2), l.get("avail_s")) for l in lines]}, ensure_ascii=False)
    return hashlib.sha256(key_src.encode()).hexdigest()[:16]


def _batches(lines: list[dict[str, Any]]) -> list[list[dict[str, Any]]]:
    n = max(1, -(-len(lines) // CHUNK_SIZE))
    size = -(-len(lines) // n) if lines else 1
    return [lines[k : k + size] for k in range(0, len(lines), size)]


def lower_grade(models) -> bool:
    """M7e: written (partly) by a model below the best one set up now (lite, or e.g. Groq when Gemini is set up)."""
    from . import llm, llm_providers as lp  # noqa: PLC0415

    top = lp.rank(llm.best_grade())
    return any(lp.rank(lp.grade_of_label(m)) < top for m in models)


def _cached(batch: list[dict[str, Any]], cache_dir: Path, redo: bool, style: dict | None = None) -> dict | None:
    p = cache_dir / f"adapt_{_digest(batch, style)}.json"
    raw = json.loads(p.read_text()) if p.exists() else None
    return None if raw and redo and lower_grade(raw.get("_models", [])) else raw


def annotate_time(lines: list[dict[str, Any]]) -> dict[int, dict[str, float]]:
    """Each line's `avail_s`: its Japanese speech plus the silence it may borrow (clarity.available)."""
    from . import clarity  # noqa: PLC0415

    avail = clarity.available(lines)
    for ln in lines:
        ln["avail_s"] = avail[ln["id"]]["available"]
    return avail


def pending_batches(lines: list[dict[str, Any]], cache_dir: Path, redo: bool = False, style: dict | None = None,
                    keep: dict[int, dict] | None = None) -> int:
    annotate_time(lines)
    old = kept(lines, keep)
    todo = [ln for ln in lines if ln["id"] not in old]
    return sum(_cached(b, cache_dir, redo, style) is None for b in _batches(todo)) if todo else 0


def load_script(cdir: Path) -> dict[int, dict]:
    """The script of the last prepare: `script.json` (written before rewrites and overrides), else, for clips prepared
    before it existed, the job's lines.json."""
    p = cdir / "script.json"
    if p.exists():
        return {int(k): v for k, v in json.loads(p.read_text()).items()}
    p = cdir / "job" / "lines.json"
    if not p.exists():
        return {}
    return {ln["id"]: {"sub_text": ln.get("sub_text"), **{k: ln[k] for k in SCRIPT_KEYS if k in ln}}
            for ln in json.loads(p.read_text()).get("lines", [])}


def save_script(cdir: Path, lines: list[dict[str, Any]]) -> None:
    (cdir / "script.json").write_text(json.dumps(
        {str(ln["id"]): {"sub_text": ln["sub_text"], **{k: ln[k] for k in SCRIPT_KEYS if k in ln}} for ln in lines},
        ensure_ascii=False, indent=1))


def misaligned(lines: list[dict[str, Any]], dub: dict[int, str]) -> set[int]:
    """Lines whose dub text belongs to a neighbouring subtitle (a model that slips by one
    id), plus lines that share no content word with their own subtitle inside such a slip."""
    def w(t: str) -> set[str]:
        return set(re.findall(r"[a-z]+", t.lower().replace("'", "").replace("’", "")))

    def sim(a: set, b: set) -> float:
        return len(a & b) / max(1, len(a | b))

    bad: set[int] = set()
    for k, l in enumerate(lines):
        t = w(dub.get(l["id"], ""))
        if not t:
            continue
        near = [w(lines[j]["sub_text"]) for j in range(max(0, k - 2), min(len(lines), k + 3)) if j != k]
        own = sim(t, w(l["sub_text"]))
        best = max((sim(t, n) for n in near), default=0.0)
        if best >= 0.5 and best > own + 0.25:
            bad.add(l["id"])
    pos = {l["id"]: k for k, l in enumerate(lines)}
    for i in list(bad):  # right next to a slip: a lost meaning is a slip too
        for j in range(pos[i] - 3, pos[i] + 4):
            if 0 <= j < len(lines):
                l = lines[j]
                t = w(dub.get(l["id"], ""))
                if t and sim(t, w(l["sub_text"])) < 0.4:
                    bad.add(l["id"])
    return bad


SCRIPT_KEYS = ("dub_text", "skip", "emotion_hint", "script_by", "borrow_s")


def kept(lines: list[dict[str, Any]], keep: dict[int, dict] | None) -> dict[int, dict]:
    """Applying fixes: each line's script from the last prepare (same id and subtitle), so a re-dub never writes the
    other lines again (a changed prompt or model would otherwise miss the cache and rewrite the whole episode)."""
    if not keep:
        return {}
    return {ln["id"]: keep[ln["id"]] for ln in lines
            if ln["id"] in keep and keep[ln["id"]].get("sub_text") == ln["sub_text"] and "dub_text" in keep[ln["id"]]}


def adapt_lines(lines: list[dict[str, Any]], cache_dir: Path, redo: bool = False,
                style: dict | None = None, known: list[str] | tuple[str, ...] = (),
                keep: dict[int, dict] | None = None) -> list[dict[str, Any]]:
    """Return lines with dub_text/skip/emotion_hint filled. Every batch is cached as soon
    as it is answered, so an interrupted run never repeats a paid-for request.
    M7e: `style` is the series' translation style; each line gets `script_by` (the model that wrote it).
    `keep` (applying fixes): the last prepared script by line id; those lines keep their text exactly and only lines
    without one are sent to the language model."""
    from .core import style as st  # noqa: PLC0415

    cache_dir.mkdir(parents=True, exist_ok=True)
    avail = annotate_time(lines)  # the real time each line has, borrowable silence included (the model is told)
    old = kept(lines, keep)
    results: dict[int, dict[str, Any]] = {i: {"dub_text": r["dub_text"], "skip": bool(r.get("skip")),
                                              "emotion_hint": r.get("emotion_hint", "")} for i, r in old.items()}
    by: dict[int, str] = {i: r["script_by"] for i, r in old.items() if r.get("script_by")}
    used: set[str] = set()
    client = None
    todo = [ln for ln in lines if ln["id"] not in old]
    if old:
        print(f"Applying fixes: {len(old)} line(s) keep their script" + (f"; {len(todo)} new line(s) to write" if todo else ""))
    batches = _batches(todo) if todo else []
    for n, batch in enumerate(batches, 1):
        cache_file = cache_dir / f"adapt_{_digest(batch, style)}.json"
        raw = _cached(batch, cache_dir, redo, style)
        if raw is not None:
            ms = raw.pop("_models", [])
            used |= set(ms)
            first = raw.pop("_by", {})
            results |= {int(k): v for k, v in raw.items()}
            by |= {int(k): first.get(k) or (ms[0] if ms else "") for k in raw}
            continue
        print(f"Gemini dub script, batch {n}/{len(batches)} ({len(batch)} lines)...")
        script, m = _call(None, model_name(), _build_payload(lines, batch), style=style)
        ids = {l["id"] for l in batch}
        got = {dl.id: dl.model_dump() for dl in script.lines if dl.id in ids}
        models = {m}
        wrote = {i: m for i in got}
        off = [l for l in batch if l["id"] in got and not got[l["id"]]["skip"]
               and far_off(l, got[l["id"]]["dub_text"])]
        lost = [l for l in batch if l["id"] not in got]
        if off or lost:
            print(f"  fixing {len(off)} lines outside their word range and {len(lost)} missing lines...")
            payload = [{"id": l["id"], "target_s": round(target_s(l), 2),
                        "available_s": round(float(l.get("avail_s") or target_s(l)), 2), "min_words": word_budget(l)[0],
                        "max_words": word_budget(l)[1],
                        "problem": budget_problem(l, got[l["id"]]["dub_text"]) if l["id"] in got else "missing",
                        "subtitle": l["sub_text"], "current_dub": got.get(l["id"], {}).get("dub_text", ""),
                        "emotion_hint": got.get(l["id"], {}).get("emotion_hint", "")} for l in off + lost]
            try:
                script, m = _call(client, model_name(), payload, REPAIR_PROMPT, style=style)
                models.add(m)
                for dl in script.lines:
                    if dl.id in ids and dl.dub_text.strip():
                        got[dl.id] = {**dl.model_dump(), "skip": False}
                        wrote[dl.id] = m
            except RuntimeError as e:
                print(f"  {e}; keeping the first version of these lines")
        if cache_file.exists() and "lite" in m:
            print("  only the weak model answered; keeping the earlier text")
            raw = json.loads(cache_file.read_text())
            ms = raw.pop("_models", [])
            used |= set(ms)
            first = raw.pop("_by", {})
            results |= {int(k): v for k, v in raw.items()}
            by |= {int(k): first.get(k) or (ms[0] if ms else "") for k in raw}
            continue
        if len(got) >= 0.9 * len(batch):  # never cache a truncated answer
            cache_file.write_text(json.dumps({"_models": sorted(models), "_by": {str(k): v for k, v in wrote.items()},
                                              **got}, ensure_ascii=False, indent=2))
        used |= models
        results |= got
        by |= wrote
    missing = [l["id"] for l in lines if l["id"] not in results]
    if missing:
        print(f"  WARNING: no Gemini text for ids {missing}; using the subtitle text.")
    if used:
        print(f"Dub script written by: {', '.join(sorted(used))}")
    wrong = misaligned(lines, {i: r["dub_text"] for i, r in results.items() if not r["skip"]})
    for l in lines:
        if l["id"] in wrong and l["id"] not in old:
            print(f"  #{l['id']}: Gemini answered with another line's text ({results[l['id']]['dub_text']!r}); "
                  f"using the subtitle {l['sub_text']!r}")
            sub = l["sub_text"] if st.clean(style)["honorifics"] == "keep" else \
                re.sub(r"-(kun|san|chan|senpai|sama)\b", "", l["sub_text"])
            results[l["id"]] = {**results[l["id"]], "dub_text": sub}
    if todo:  # kept lines are never rewritten
        clear_up(todo, results, by, cache_dir, style, known)
    out = []
    for ln in lines:
        r = results.get(ln["id"], {"dub_text": ln["sub_text"], "skip": False, "emotion_hint": ""})
        text = r["dub_text"].strip()
        row = {**ln, "dub_text": text, "skip": bool(r["skip"]), "emotion_hint": r["emotion_hint"],
               **({"script_by": by[ln["id"]]} if by.get(ln["id"]) else {})}
        if ln["id"] in old:  # exactly as last time, run-on room included (the line's audio stays cached)
            if old[ln["id"]].get("borrow_s") is not None:
                row["borrow_s"] = old[ln["id"]]["borrow_s"]
            out.append(row)
            continue
        # a line longer than its own Japanese speech allows borrows the silence after it (the GPU worker's run-on
        # room); lines that fit get no key, so their cached audio stays valid
        if not row["skip"] and word_count(text) > round(target_s(ln) * MAX_WPS) and avail[ln["id"]]["after"] > 0.05:
            row["borrow_s"] = avail[ln["id"]]["after"]
        out.append(row)
    return out


def clear_up(lines: list[dict[str, Any]], results: dict[int, dict[str, Any]], by: dict[int, str], cache_dir: Path,
             style: dict | None, known: list[str] | tuple[str, ...] = ()) -> list[int]:
    """Clarity check after adaptation: lines that lost most of their words, a name or the question are rewritten in
    ONE batched request (cached; none when nothing is flagged). Returns the rewritten ids."""
    from . import clarity, llm  # noqa: PLC0415
    from .core import style as st  # noqa: PLC0415

    cur = [{**l, "dub_text": results[l["id"]]["dub_text"], "skip": results[l["id"]]["skip"]}
           for l in lines if l["id"] in results]
    bad = clarity.flagged(cur, known)
    if not bad:
        return []
    key = hashlib.sha256(json.dumps([clarity.PROMPT, st.system_prompt("", style), model_name(),
                                     [(l["id"], l["sub_text"], l["dub_text"], l.get("avail_s")) for l in cur
                                      if l["id"] in bad]], ensure_ascii=False).encode()).hexdigest()[:16]
    p = cache_dir / f"clarity_{key}.json"
    if p.exists():
        raw = json.loads(p.read_text())
        got, model = {int(k): v for k, v in raw["lines"].items()}, raw.get("model")
    else:
        print(f"Clarity check: {len(bad)} line(s) lost meaning, a name or the question; rewriting them in one request...")
        try:
            got, model = clarity.rewrite(cur, sorted(bad), known, style)
        except llm.BestUnavailable:
            raise
        except RuntimeError as e:
            print(f"  {e}; keeping the first version of these lines")
            return []
        p.write_text(json.dumps({"model": model, "lines": {str(k): v for k, v in got.items()}}, ensure_ascii=False, indent=2))
    for i, t in got.items():
        print(f"  #{i}: {results[i]['dub_text']!r} -> {t!r}")
        results[i] = {**results[i], "dub_text": t}
        if model:
            by[i] = model
    return sorted(got)


def apply_rewrites(lines: list[dict[str, Any]], path: Path) -> list[dict[str, Any]]:
    """Reuse texts the Colab rewrite loop found to fit (saved by assemble, per clip).
    Runs before the overrides, so manual fixes always win."""
    if not path.exists():
        return lines
    saved = {(r["id"], r["sub_text"]): r for r in json.loads(path.read_text())}
    n = 0
    for ln in lines:
        r = saved.get((ln["id"], ln["sub_text"]))
        if r and not ln["skip"]:
            ln["rewritten_from"], ln["dub_text"] = ln["dub_text"], r["to"]
            n += 1
    if n:
        print(f"Reused {n} rewrite(s) from {path.relative_to(DATA_ROOT)}")
    return lines


HONORIFIC = re.compile(r"-(kun|san|chan|sama|senpai|sensei)\b", re.I)


def mark_chants(lines: list[dict[str, Any]], names: list[str]) -> list[int]:
    """Crowd chants of one name stay original: a line that is nothing but one name shouted
    three or more times ("Sendo! Sendo! Sendo!"), or shouted again by another line within a
    few seconds ("-Sendo! -Sendo!"). A single call, a question or a name with an honorific
    ("Takamura-kun!") is somebody speaking and is dubbed."""
    low = {n.lower() for n in names}

    def shout(l: dict[str, Any]) -> tuple[str, int] | None:
        t = l["sub_text"]
        w = [x.lower() for x in re.findall(r"[A-Za-z']+", t)]
        if not w or len(set(w)) != 1 or w[0] not in low or HONORIFIC.search(t) or re.search(r"[?…]|\.\.", t):
            return None
        return w[0], len(w)

    hits = [(l, s) for l in lines if (s := shout(l)) and ("!" in l["sub_text"] or s[1] >= 3)]
    found = []
    for l, (name, n) in hits:
        if n >= 3 or any(o is not l and x[0] == name and o["start"] - l["end"] < 5 and l["start"] - o["end"] < 5
                         for o, x in hits):
            l["skip"], l["chant"] = True, True
            found.append(l["id"])
    return found


TAKE_KEYS = ("take_seed", "emo_ref_line", "emo_wide", "room_s", "force_bank")  # the app's take fixes (colab_worker.TAKE_KEYS)


def apply_overrides(lines: list[dict[str, Any]], path: Path) -> list[dict[str, Any]]:
    """Merge manual fixes from work/overrides.json.

    Format: {"lines": [{"match": "<exact subtitle text>" | "id": 12, "occurrence": 2,
                        "dub_text": "...", "emotion_hint": "...", "skip": false}, ...]}
    "match" is preferred: ids shift when the window or splitting changes.
    "speaker_like" (a line number): this line is spoken by the same character as that
    line. "character" (a name): this line is spoken by that character. Both override both the audio grouping and Gemini's character guess.
    "occurrence" (optional, 1-based) picks the Nth line with that text in the window,
    for repeated lines; without it every matching line is changed.
    """
    if not path.exists():
        return lines
    rules = json.loads(path.read_text()).get("lines", [])
    norm = lambda t: re.sub(r"\s+", " ", t).strip().lower()  # noqa: E731
    used = [False] * len(rules)
    seen = [0] * len(rules)
    for ln in lines:
        for i, r in enumerate(rules):
            hit = ("match" in r and norm(r["match"]) == norm(ln["sub_text"])) or ("match" not in r and r.get("id") == ln["id"])
            if not hit:
                continue
            seen[i] += 1
            if "occurrence" in r and seen[i] != r["occurrence"]:
                continue
            used[i] = True
            for k in ("dub_text", "emotion_hint", "skip", "speaker_like", "character", "duck_extra", *TAKE_KEYS):
                if k in r:
                    ln["character_override" if k == "character" else k] = r[k]
            if "dub_text" in r and "skip" not in r:
                ln["skip"] = False
                ln.pop("chant", None)
            ln["override"] = True
            if "dub_text" in r:
                ln["text_override"] = True  # the Colab rewrite loop never touches a manual text
    by_id = {l["id"]: l for l in lines}
    for ln in lines:
        if "speaker_like" in ln:
            t = by_id.get(ln["speaker_like"])
            if t is None or t is ln or t.get("skip"):
                print(f"  WARNING: #{ln['id']} speaker_like {ln['speaker_like']} is not another dubbed line; ignored")
                del ln["speaker_like"]
    n = sum(used)
    print(f"Applied {n} override rule(s) from {path.relative_to(DATA_ROOT)}")
    for r, u in zip(rules, used):
        if not u:
            occ = f" (occurrence {r['occurrence']})" if "occurrence" in r else ""
            print(f"  WARNING: override matched no line in this window: {r.get('match', r.get('id'))!r}{occ}")
    return lines


def check_main() -> None:
    """`uv run gemini-check` — verify the key + model with a tiny structured call."""
    model = model_name()
    print(f"Model: {model}")
    demo = [{"id": 1, "start": 0.0, "end": 2.0, "duration": 2.0, "target": 1.6, "sub_text": "G-Good evening, Makunouchi-kun."}]
    script, used = _call(_client(), model, _build_payload(demo, demo))
    print(f"OK ({used}):", script.model_dump())


if __name__ == "__main__":
    check_main()

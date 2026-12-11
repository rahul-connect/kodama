"""Per-series name glossary (glossary/<series-slug>.json), built automatically.

1. prepare: Gemini lists the Japanese proper names in the episode's subtitles
   (characters, places...). New names start as status "unverified", tts = name.
2. Colab worker: Whisper transcribes generated lines containing unverified names.
   Heard correctly -> "ok". Misheard -> rule-based romaji->English respellings (no
   hyphens/spaces) are tried until Whisper hears the name -> "respelled", else "unfixed".
3. assemble merges the worker's findings back here; later clips/episodes reuse them.
4. A spelling chosen in the app (status "user", PATCH /v1/jobs/{id}/names) is never re-voted or
   overwritten by the checks; the automatic one is kept in "auto_tts" to go back to.
The respelling only ever changes the TTS text, never subtitles or dub_text.
"""

from __future__ import annotations

import hashlib
import json
import re
import sys
from datetime import date
from pathlib import Path

from pydantic import BaseModel, Field

from .paths import COLAB_DIR, DATA_ROOT


sys.path.insert(0, str(COLAB_DIR))
import tts_text  # noqa: E402  (shared with the Colab worker)

GLOSSARY_DIR = DATA_ROOT / "glossary"


class Name(BaseModel):
    name: str = Field(description="Exact spelling as written in the subtitles, e.g. 'Makunouchi'.")
    kind: str = Field(description="person | place | group | other")


class NameList(BaseModel):
    names: list[Name]


PROMPT = """\
Below are the English subtitles of one anime episode. List every Japanese proper \
name that a voice actor would have to pronounce: character names (given and family \
names separately, e.g. "Ryuhei" and "Sawamura"), nicknames, places, gyms/teams/schools \
written in romaji. Use the exact spelling from the subtitles, without honorifics \
(-kun, -san...). Also list the name part of named special moves (e.g. "Dempsey" of "Dempsey Roll"). \
Do NOT include English words, titles (Champion), or names that are \
ordinary English words. Return each name once.
"""


def series_name(stem: str) -> str:
    """'[Group] Hajime_no_Ippo - 03 (1080p)' / 'Hajime_no_Ippo_sample' -> 'Hajime no Ippo'."""
    s = re.sub(r"[\[(].*?[\])]", " ", stem)
    s = re.sub(r"[._]+", " ", s)
    s = re.split(r"(?i)\s(?:-\s|s\d+e\d+|e\d{1,3}\b|ep\s?\d+|episode\s?\d+|\d{1,3}(?:v\d)?\b|\d{3,4}p\b|sample\b|"
                 r"bd\b|web\b|bluray\b)", " " + s)[0]
    return " ".join(s.split()) or stem


def slug(series: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", series.lower()).strip("-")


def _key(name: str) -> str:
    return " ".join(re.sub(r"[^a-z0-9]+", " ", name.lower()).split())


def known_series() -> list[dict]:
    """Every series with a glossary file: {"name", "aliases", "path"} (M6: one series across seasons)."""
    out = []
    for p in sorted(GLOSSARY_DIR.glob("*.json")) if GLOSSARY_DIR.exists() else []:
        try:
            g = json.loads(p.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        out.append({"name": g.get("series") or p.stem, "aliases": list(g.get("aliases") or []), "path": p})
    return out


def find_series(name: str) -> str | None:
    """A known series whose name or alias is `name` (case and punctuation ignored)."""
    k = _key(name)
    for s in known_series():
        if k in {_key(s["name"]), *map(_key, s["aliases"])}:
            return s["name"]
    return None


def series_for(stem: str) -> str:
    """The series a file belongs to, without an LLM: a known name or alias (exact), else the known series
    whose name starts the file's own series name ("Hajime no Ippo" for "Hajime no Ippo New Challenger",
    "... Rising", S03 files), else the file's own series name (a new series)."""
    raw = series_name(stem)
    hit = find_series(raw)
    if hit:
        return hit
    words = _key(raw).split()
    best = None
    for s in known_series():
        for n in (s["name"], *s["aliases"]):
            w = _key(n).split()
            if w and words[:len(w)] == w and (best is None or len(w) > best[0]):
                best = (len(w), s["name"])
            # the short title the file starts with: "Ippo_S03E02" / "Ippo Rising02 test" -> "Hajime no Ippo"
            # (the known name ends with it; one word must be a real name, at least 4 letters)
            for k in range(len(w) - 1, 0, -1):
                tail = w[k:]
                if words[:len(tail)] == tail and len("".join(tail)) >= 4 and (best is None or len(tail) > best[0]):
                    best = (len(tail), s["name"])
    return best[1] if best else raw


def use_series(stem: str, name: str) -> str:
    """The user's choice when adding a video: a known series (the file's own name becomes its alias) or a
    new one (created now, so later files with this name join it). Returns the series name."""
    name = " ".join(str(name).split())[:80]
    raw = series_name(stem)
    known = find_series(name)
    target = known or name
    g = load_series(target)
    if _key(raw) != _key(target) and _key(raw) not in map(_key, g.get("aliases") or []) and find_series(raw) in (None, target):
        g["aliases"] = sorted({*(g.get("aliases") or []), raw})
    save_series(target, g)
    return target


def series_path(series: str) -> Path:
    return GLOSSARY_DIR / f"{slug(series)}.json"


def load_series(series: str) -> dict:
    p = series_path(series)
    if p.exists():
        return json.loads(p.read_text())
    return {"series": series, "names": {}, "extracted": []}


def save_series(series: str, g: dict) -> Path:
    p = series_path(series)
    p.parent.mkdir(parents=True, exist_ok=True)  # glossary/ may be empty or missing (a fresh clone, a release build)
    g["names"] = dict(sorted(g["names"].items()))
    p.write_text(json.dumps(g, ensure_ascii=False, indent=2) + "\n")
    return p


def path_for(stem: str) -> Path:
    return series_path(series_for(stem))


def load(stem: str) -> dict:
    return load_series(series_for(stem))


def save(stem: str, g: dict) -> Path:
    return save_series(series_for(stem), g)


_RANK = {"user": 3, "respelled": 2, "ok": 2}


def _rank(e: dict) -> int:
    r = _RANK.get(e.get("status"), 0)
    return r if r != 2 or e.get("checked") or e.get("votes") else 1


def merge(src: dict, dst: dict) -> dict:
    """Fold one series glossary into another: per name the better-tested entry wins (the user's spelling >
    checked by the GPU > unverified; dst on a tie); names, extracted digests, stammers and aliases are unioned."""
    out = json.loads(json.dumps(dst))
    for n, e in src.get("names", {}).items():
        d = out["names"].get(n)
        if d is None or _rank(e) > _rank(d):
            out["names"][n] = e
    out["extracted"] = sorted({*out.get("extracted", []), *src.get("extracted", [])})
    st = {**src.get("stammers", {}), **out.get("stammers", {})}
    if st:
        out["stammers"] = st
    al = {*(out.get("aliases") or []), *(src.get("aliases") or [])}
    if _key(src.get("series", "")) != _key(out.get("series", "")):
        al.add(src["series"])
    al.discard(out.get("series"))
    if al:
        out["aliases"] = sorted(al)
    return out


def _sub_text(sub_path: Path) -> tuple[str, str]:
    text = "\n".join(re.sub(r"<[^>]+>|\{[^}]*\}", "", l) for l in sub_path.read_text(errors="ignore").splitlines()
                     if l.strip() and not re.match(r"^\d+$|^\d\d:\d\d:\d\d[,.]\d+ -->", l.strip()))
    digest = hashlib.sha256(text.encode()).hexdigest()[:16]
    return text, digest


def name_lines(text: str) -> list[str]:
    """Only the subtitle lines that can hold a name, each once: a capitalised word after the first one, or a first
    word followed by a comma / ! / ? ("Ippo, wait!"). A whole episode's ~470 lines become ~150: one request on
    Groq instead of three, and far fewer tokens on Gemini."""
    seen, out = set(), []
    for line in text.splitlines():
        t = line.strip()
        if not t or t in seen:
            continue
        words = t.split()
        if any(re.match(r"[A-Z][a-z']", w) for w in words[1:]) or re.match(r"[A-Z][A-Za-z']+[,!?]", t):
            seen.add(t)
            out.append(t)
    return out


def needs_extraction(stem: str, sub_path: Path) -> bool:
    return _sub_text(sub_path)[1] not in load(stem).get("extracted", [])


def extract_names(stem: str, sub_path: Path) -> dict:
    """Ask Gemini once per subtitle file for proper names; add new ones to the glossary."""
    g = load(stem)
    text, digest = _sub_text(sub_path)
    if digest in g.get("extracted", []):
        return g
    print(f"Extracting character/place names for '{g['series']}' with Gemini ...")
    from . import llm  # noqa: PLC0415

    found: NameList | None = None
    try:
        found, _ = llm.ask("name list", name_lines(text), lambda part: PROMPT + "\n\n" + "\n".join(part), NameList,
                           list_field="names", rounds=3, out_per_item=2, light=True)
    except RuntimeError as e:
        print(f"  {e}")
    if not found:
        print("  name extraction failed; continuing without new names")
        return g
    added = []
    for n in found.names:
        name = n.name.strip()
        if not re.fullmatch(r"[A-Z][A-Za-z']+", name) or name in g["names"]:
            continue
        if not re.search(rf"\b{re.escape(name)}\b", text):  # must really occur in the subtitles
            continue
        g["names"][name] = {"tts": name, "status": "unverified", "kind": n.kind}
        added.append(name)
    g.setdefault("extracted", []).append(digest)
    p = save(stem, g)
    print(f"  {len(added)} new names -> {p.relative_to(DATA_ROOT)}: {', '.join(added) or '-'}")
    return g


_WORD = re.compile(r"[A-Za-z][A-Za-z'\u2010\u2011-]*")


def fix_spellings(text: str, names: list[str]) -> str:
    """The series' own spelling of its names in machine-translated text (M6b): "Shima-bukuro" -> "Shimabukuro"
    (the same letters), "Dempshi Roll" -> "Dempsey Roll" (a close capitalised word of 6+ letters, same first
    three letters). Known names and ordinary lower-case words are never changed."""
    from difflib import SequenceMatcher  # noqa: PLC0415

    keys = {_key(n).replace(" ", ""): n for n in names if n}

    def one(w: str) -> str:
        k = re.sub(r"[^a-z]", "", w.lower())
        if not w or w in keys.values() or not w[0].isupper():
            return w
        if k in keys:
            return keys[k]
        if re.search(r"[\u2010\u2011-]", w):  # "Kamogawa-san", "Makanouchi-kun": each part on its own
            return "".join(one(x) for x in re.split(r"([\u2010\u2011-])", w))
        if len(k) >= 6:
            best = max(((SequenceMatcher(None, k, n).ratio(), n) for n in keys if len(n) >= 6 and n[:3] == k[:3]),
                       default=(0.0, ""))
            if best[0] >= 0.7:
                return keys[best[1]]
        return w

    return _WORD.sub(lambda m: one(m.group(0)), text)


def tts_spelling(g: dict) -> dict[str, str]:
    return {n: e["tts"] for n, e in g["names"].items() if e.get("tts") and e["tts"] != n}


def apply(lines: list[dict], g: dict) -> None:
    """Set tts_text (dub_text with verified respellings); names_in list for the worker."""
    spell = {n: e.get("tts") or n for n, e in g["names"].items()}
    for ln in lines:
        ln.pop("tts_text", None)
        if ln.get("skip") or not ln.get("dub_text"):
            continue
        ln["names"] = [n for n in g["names"] if re.search(rf"\b{re.escape(n)}\b", ln["dub_text"])]
        if not ln["names"]:
            ln.pop("names")
        t = tts_text.build(ln["dub_text"], spell, {**(g.get("stammers") or {}), **(ln.get("stammer_forms") or {})})
        if t != ln["dub_text"]:
            ln["tts_text"] = t


def pin_stammers(lines: list[dict], previous: dict, g: dict) -> int:
    """Keep the stammer form each line was actually spoken with last time (the series-wide
    table may now prefer another form, which would regenerate a line that was fine)."""
    import itertools  # noqa: PLC0415

    old = {(l["id"], l["sub_text"], l["dub_text"]): l.get("tts_text") or l["dub_text"]
           for l in previous.get("lines", []) if not l.get("skip") and not l.get("pending")}
    variants = {n: {n, e.get("tts") or n, *(e.get("tried") or {})} for n, e in g["names"].items()}

    def plain(t: str) -> str:  # names written back the same way, whatever spelling was spoken
        for n, vs in variants.items():
            for v in sorted(vs, key=len, reverse=True):
                t = re.sub(rf"\b{re.escape(v)}\b", n, t)
        return t

    n = 0
    for ln in lines:
        was = old.get((ln["id"], ln["sub_text"], ln.get("dub_text")))
        toks = [t.lower() for t, _ in tts_text.stammers(ln.get("dub_text") or "")]
        if not was or not toks:
            continue
        for combo in itertools.product(tts_text.FORMS, repeat=len(toks)):
            f = dict(zip(toks, combo))
            if plain(tts_text.build(ln["dub_text"], {}, f)) == plain(was):
                ln["stammer_forms"] = f
                n += 1
                break
    return n


def merge_updates(stem: str, updates: dict) -> list[str]:
    """Merge the worker's name checks into the glossary. Returns human-readable changes."""
    if not updates:
        return []
    g = load(stem)
    changes = []
    for name, u in updates.items():
        e = g["names"].setdefault(name, {"tts": name, "status": "unverified", "kind": "person"})
        if e.get("status") == "user":  # the user's spelling wins over the GPU's checks
            continue
        before = (e.get("status"), e.get("tts"))
        e.update({k: u[k] for k in ("tts", "status", "heard", "tried") if k in u})
        if u.get("new_tests"):  # respellings tested on Colab: [heard correctly, tried] per spelling
            e.setdefault("heard_in_lines", {})[f"colab_test_{date.today().isoformat()}"] = u["new_tests"]
            e["retry"] = False
        e["checked"] = date.today().isoformat()
        if (e["status"], e["tts"]) != before:
            changes.append(f"{name}: {e['status']}" + (f" -> TTS spelling '{e['tts']}'" if e["tts"] != name else "")
                           + (f" (Whisper heard '{u.get('heard')}')" if u.get("heard") else ""))
    save(stem, g)
    return changes


def add_line_evidence(stem: str, run: str, lines: list[dict], heard: dict) -> int:
    """Remember, per name and spelling, how often Whisper heard the name correctly in the
    generated lines of one run (`heard`: {line id: transcript}). Stored per run, so
    re-adding the same run never counts twice."""
    import names_check as nc  # noqa: PLC0415

    g = load(stem)
    n = 0
    for e in g["names"].values():
        e.get("heard_in_lines", {}).pop(run, None)
    for ln in lines:
        t = heard.get(str(ln["id"]))
        if t is None or ln.get("skip"):
            continue
        spoken = ln.get("tts_text") or ln.get("dub_text") or ""
        for name, e in g["names"].items():
            if not re.search(rf"\b{re.escape(name)}", ln.get("dub_text") or ""):
                continue
            used = next((s for s in sorted({name, e.get("tts") or name, *(e.get("tried") or {})}, key=len, reverse=True)
                         if re.search(rf"\b{re.escape(s)}", spoken)), None)
            if used is None:
                continue
            c = e.setdefault("heard_in_lines", {}).setdefault(run, {}).setdefault(used, [0, 0])
            c[0] += int(nc.heard_ok(name, t)[0])
            c[1] += 1
            n += 1
    save(stem, g)
    return n


def spelling_votes(name: str, e: dict) -> dict[str, list[int]]:
    """{spelling: [times Whisper heard the name, times tried]} from the Colab name checks
    and from the generated lines of every run."""
    import names_check as nc  # noqa: PLC0415

    votes: dict[str, list[int]] = {}

    def add(s: str, ok: bool) -> None:
        v = votes.setdefault(s, [0, 0])
        v[0] += int(ok)
        v[1] += 1

    if e.get("heard"):  # the name check speaks the plain spelling first
        add(name, nc.heard_ok(name, e["heard"])[0])
    for s, t in (e.get("tried") or {}).items():
        add(s, nc.heard_ok(name, t)[0])
    for run in (e.get("heard_in_lines") or {}).values():
        for s, (ok, n) in run.items():
            v = votes.setdefault(s, [0, 0])
            v[0] += ok
            v[1] += n
    return votes


def choose_spellings(stem: str) -> list[str]:
    """One TTS spelling per name for the whole series: the spelling Whisper heard correctly
    at the highest rate (names_check.best_spelling). A name still under 70 % gets
    "retry": the Colab worker then tests new respellings before generating any line.
    Returns one printable line per name with evidence."""
    import names_check as nc  # noqa: PLC0415

    g = load(stem)
    out = []
    for name, e in sorted(g["names"].items()):
        if e.get("status") == "user":  # chosen in the app (review → name pronunciation): never re-voted
            out.append(f"{name:12} -> {e.get('tts') or name:14} (set by you)")
            continue
        votes = spelling_votes(name, e)
        if not votes:
            continue
        before = e.get("tts") or name
        pick = nc.best_spelling(votes, before)
        e["tts"] = pick
        if votes.get(pick, [0])[0] > 0:
            e["status"] = "ok" if pick == name else "respelled"
        e["votes"] = votes
        e["retry"] = nc.needs_retry(name, votes, pick)
        ev = ", ".join(f"{s} {v[0]}/{v[1]}" for s, v in sorted(votes.items(), key=lambda kv: -nc.pass_rate(kv[1])))
        out.append(f"{name:12} -> {pick:14} (heard correctly/tried: {ev})"
                   + (f"  [was {before}]" if pick != before else "")
                   + (f"  <- under {nc.RETRY_BELOW:.0%}: Colab tests {nc.variants(name, exclude=votes)}" if e["retry"] else ""))
    save(stem, g)
    return out


def merge_stammers(stem: str, forms: dict) -> None:
    """Remember which spoken form of a stammer worked ({"th-there": "repeat"})."""
    if forms:
        g = load(stem)
        g.setdefault("stammers", {}).update(forms)
        save(stem, g)

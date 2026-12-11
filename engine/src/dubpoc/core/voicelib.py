"""Series voice library (M6, docs/API.md "Voice library"): per series, each character's best clean original
lines as short mono clips + a speaker embedding each, on this Mac only (<app-data>/voices/<series>/).

- After every dub (`add_clip`), the clip's clean lines that the audio confirms as their character (the
  voice-reference rules of colab/character_bank.py) are added; at most MAX_CHAR_S per character, the best kept.
- A character's reference is chosen across episodes (6-10 s, at least 3 s) unless the user picked clips.
- `ship` puts the references (+ every character's voice centroid, for naming unnamed voices) into a job
  (job/library/), where the GPU worker uses them for characters with little clean speech of their own.
- A series not used for UNUSED_DAYS is deleted (`cleanup`) unless it is kept.
Nothing here needs the GPU: features and embeddings come from the 16 kHz voice the Mac keeps (results/vocals.flac).
"""

from __future__ import annotations

import hashlib
import json
import re
import shutil
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import numpy as np
import soundfile as sf

from ..paths import COLAB_DIR
from .appdata import app_dir

sys.path.insert(0, str(COLAB_DIR))
import character_bank as cb  # noqa: E402
import speaker_embed as se  # noqa: E402

VERSION = 1
MAX_CHAR_S = 40.0  # clips kept per character
MAX_CANDIDATES = 12
UNUSED_DAYS = 42  # 6 weeks
REF_SR = 44100
SAME_TIME_S = 0.5  # one line of one episode is one clip, even when two jobs cut the same scene
EMBED = se.embed  # tests replace it (no ONNX model)


def now() -> datetime:
    return datetime.now(timezone.utc)


def iso(t: datetime | None) -> str | None:
    return t.strftime("%Y-%m-%dT%H:%M:%SZ") if t else None


def parse_iso(s: str | None) -> datetime | None:
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc) if s else None


def slug(series: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", series.lower()).strip("-")


def root() -> Path:
    return app_dir() / "voices"


def lib_dir(series: str) -> Path:
    return root() / slug(series)


def exists(series: str) -> bool:
    return (lib_dir(series) / "library.json").exists()


def load(series: str) -> dict:
    p = lib_dir(series) / "library.json"
    if p.exists():
        return json.loads(p.read_text())
    return {"version": VERSION, "series": series, "keep": False, "last_used": None, "characters": {}}


def save(lib: dict) -> None:
    d = lib_dir(lib["series"])
    d.mkdir(parents=True, exist_ok=True)
    tmp = d / "library.json.part"
    tmp.write_text(json.dumps(lib, ensure_ascii=False, indent=1))
    tmp.replace(d / "library.json")


def all_series() -> list[dict]:
    out = []
    for p in sorted(root().glob("*/library.json")) if root().exists() else []:
        try:
            out.append(json.loads(p.read_text()))
        except (OSError, json.JSONDecodeError):
            continue
    return out


def size_bytes(series: str) -> int:
    d = lib_dir(series)
    return sum(f.stat().st_size for f in d.rglob("*") if f.is_file()) if d.exists() else 0


def expires_at(lib: dict) -> str | None:
    t = parse_iso(lib.get("last_used"))
    return None if lib.get("keep") or not t or not exists(lib["series"]) else iso(t + timedelta(days=UNUSED_DAYS))


def touch(series: str) -> None:
    """A job of the series was prepared or dubbed (the cleanup counts from here)."""
    if exists(series):
        lib = load(series)
        lib["last_used"] = iso(now())
        save(lib)


def delete(series: str) -> int:
    n = size_bytes(series)
    shutil.rmtree(lib_dir(series), ignore_errors=True)
    return n


def cleanup(at: datetime | None = None) -> list[str]:
    """Delete the libraries not used for UNUSED_DAYS (unless kept). Returns the series deleted."""
    at = at or now()
    gone = []
    for lib in all_series():
        t = parse_iso(lib.get("last_used"))
        if not lib.get("keep") and t and at - t > timedelta(days=UNUSED_DAYS):
            delete(lib["series"])
            gone.append(lib["series"])
    return gone


def set_keep(series: str, keep: bool) -> None:
    lib = load(series)
    lib["keep"] = bool(keep)
    if not lib.get("last_used"):
        lib["last_used"] = iso(now())
    save(lib)


# ------------------------------------------------------------------ names
def canonical(lib: dict, name: str) -> str | None:
    k = (name or "").strip().lower()
    for n, c in lib["characters"].items():
        if k == n.lower() or k in (a.lower() for a in c.get("aliases", [])):
            return n
    return None


class NotFound(KeyError):
    def __init__(self, code: str, what: str):
        super().__init__(what)
        self.code, self.what = code, what


def rename(series: str, old: str, new: str, create: bool = False) -> None:
    """Series-wide: every episode shows the new name (`service.lines` maps the old one, now an alias), later dubs that
    say the old name use the same voice. `create`: a character of the episode with no saved voice yet (e.g. just
    added with "New character…") gets an entry holding the alias, so the rename still holds."""
    lib = load(series)
    n = canonical(lib, old)
    new = " ".join(str(new or "").split())[:60]
    if not new:
        raise ValueError("The new name is empty.")
    if not n and create and " ".join(str(old or "").split()):
        if canonical(lib, new):
            raise ValueError(f"{new} is already a character of this series: merge them instead.")
        lib["characters"][new] = {"aliases": [" ".join(old.split())[:60]], "clips": [], "reference": None}
        save(lib)
        return
    if not n:
        raise NotFound("character_not_found", old)
    other = canonical(lib, new)
    if other and other != n:
        raise ValueError(f"{new} is already a character of this series: merge them instead.")
    c = lib["characters"].pop(n)
    c["aliases"] = sorted({*c.get("aliases", []), n} - {new})
    lib["characters"][new] = c
    save(lib)


def merge(series: str, src: str, into: str) -> None:
    lib = load(series)
    a, b = canonical(lib, src), canonical(lib, into)
    if not a or not b:
        raise NotFound("character_not_found", src if not a else into)
    if a == b:
        raise ValueError("A character cannot be merged into itself.")
    c, d = lib["characters"].pop(a), lib["characters"][b]
    d["clips"] += c["clips"]
    d["aliases"] = sorted({*d.get("aliases", []), *c.get("aliases", []), a} - {b})
    d["reference"] = None  # automatic again: the best of both
    _prune(d)
    save(lib)
    _drop_unused_files(lib)


def merge_series(src: str, into: str) -> None:
    """Fold one series' library into another (a series that was guessed wrong): clips move over, characters with
    the same name (or alias) are joined and pruned, then the source library is deleted."""
    if slug(src) == slug(into) or not exists(src):
        return
    a, b = load(src), load(into)
    ddir = lib_dir(into) / "clips"
    ddir.mkdir(parents=True, exist_ok=True)
    for n, c in a["characters"].items():
        for x in c["clips"]:
            f = lib_dir(src) / x["file"]
            if f.exists() and not (lib_dir(into) / x["file"]).exists():
                shutil.move(str(f), lib_dir(into) / x["file"])
        k = canonical(b, n)
        if k is None:
            b["characters"][n] = c
            continue
        d = b["characters"][k]
        have = {x["id"] for x in d["clips"]}
        d["clips"] += [x for x in c["clips"] if x["id"] not in have]
        d["aliases"] = sorted({*d.get("aliases", []), *c.get("aliases", [])} - {k})
        _prune(d)
    b["episodes"] = sorted({*b.get("episodes", []), *a.get("episodes", [])})
    b["keep"] = bool(b.get("keep") or a.get("keep"))
    b["last_used"] = max(filter(None, [b.get("last_used"), a.get("last_used")]), default=None)
    save(b)
    _drop_unused_files(b)
    delete(src)


def set_reference(series: str, character: str, clips: list[str] | None) -> None:
    lib = load(series)
    n = canonical(lib, character)
    if not n:
        raise NotFound("character_not_found", character)
    c = lib["characters"][n]
    if clips is not None:
        have = {x["id"] for x in c["clips"]}
        if not isinstance(clips, list) or not clips:
            raise ValueError("clips must list clip ids, or be null for the automatic choice.")
        owner = _owner(lib, clips[0]) if clips[0] not in have else None
        if owner and owner != n:  # another character's voice for a character with too little speech of its own
            c["borrowed"], c["reference"] = f"library:{owner}", None
            save(lib)
            return
        for k in clips:
            if k not in have:
                raise NotFound("clip_not_found", str(k))
    c.pop("borrowed", None)
    c["reference"] = clips
    save(lib)


def _owner(lib: dict, clip_id: str) -> str | None:
    return next((n for n, c in lib["characters"].items() if any(x["id"] == clip_id for x in c["clips"])), None)


def remember_borrowed(cdir: Path, series: str) -> list[str]:
    """Characters the GPU gave a matching voice (too little clean speech of their own) keep it for the series: the
    next episodes and re-dubs use the same one until the user picks another ("I don't like this voice")."""
    rp = cdir / "results" / "report.json"
    if not rp.exists():
        return []
    got = [(s["name"], s["bank"]["borrowed_from"]) for s in json.loads(rp.read_text()).get("speakers") or []
           if s.get("type", "character") == "character" and (s.get("bank") or {}).get("source") == "borrowed"
           and s["bank"].get("borrowed_from")]
    if not got:
        return []
    lib = load(series)
    out = []
    for name, src in got:
        n = canonical(lib, name) or name
        c = lib["characters"].setdefault(n, {"aliases": [], "clips": [], "reference": None})
        if c.get("reference") or c.get("borrowed") == src:
            continue
        c["borrowed"] = src
        out.append(n)
    if out:
        save(lib)
    return out


# ------------------------------------------------------------------ M7e: other voices, lock
ALT_MAX = 3
ALT_S = 6.0  # seconds of speech per alternative (one or a few clips, one episode)


def alternatives(series: str, character: str, n: int = ALT_MAX) -> list[dict]:
    """2-3 other voices of a character from the series library: each the best clips of ONE episode (a voice can
    sound different per episode), not the current reference; best first. [{"id", "clips", "seconds", "episode",
    "text", "score"}]."""
    lib = load(series)
    name = canonical(lib, character)
    if not name:
        raise NotFound("character_not_found", character)
    a = analyse(lib)[name]
    if lib["characters"][name].get("borrowed") or not a["ranked"]:
        return _other_voices(lib, name, n)
    current = {r["clip"]["id"] for r in a["chosen"]}
    groups: dict[str, list[dict]] = {}
    for r in a["ranked"]:
        if r["other"] or r["clip"]["seconds"] < cb.MIN_LINE_S:
            continue
        groups.setdefault(r["clip"].get("stem") or r["clip"]["episode"], []).append(r)
    out = []
    for ep, rs in sorted(groups.items(), key=lambda kv: -kv[1][0]["q"]):
        pick, total = [], 0.0
        for r in rs:
            if total >= ALT_S:
                break
            pick.append(r)
            total += r["clip"]["seconds"]
        ids = [r["clip"]["id"] for r in pick]
        if set(ids) <= current:
            continue
        out.append({"id": f"alt{len(out) + 1}", "clips": ids, "seconds": round(total, 1), "episode": ep,
                    "text": pick[0]["clip"].get("text", ""), "score": pick[0]["score"]})
        if len(out) >= n:
            break
    if len(out) < 2:  # one episode only: different clips of it
        rest = [r for r in a["ranked"] if not r["other"] and r["clip"]["id"] not in current
                and all(r["clip"]["id"] not in o["clips"] for o in out)]
        for r in rest[: n - len(out)]:
            out.append({"id": f"alt{len(out) + 1}", "clips": [r["clip"]["id"]], "seconds": r["clip"]["seconds"],
                        "episode": r["clip"].get("stem") or r["clip"]["episode"], "text": r["clip"].get("text", ""),
                        "score": r["score"]})
    return out


def _other_voices(lib: dict, name: str, n: int) -> list[dict]:
    """A character with a given voice: other characters' voices of the series to choose from (not the current one)."""
    cur = (lib["characters"][name].get("borrowed") or "").partition(":")[2]
    an = analyse(lib)
    out = []
    for m, a in sorted(an.items(), key=lambda kv: -kv[1]["seconds"]):
        if m in (name, cur) or not a["chosen"] or lib["characters"][m].get("borrowed"):
            continue
        out.append({"id": f"alt{len(out) + 1}", "clips": [r["clip"]["id"] for r in a["chosen"]], "seconds": a["seconds"],
                    "episode": a["chosen"][0]["clip"].get("stem") or a["chosen"][0]["clip"]["episode"],
                    "text": f"{m}'s voice", "score": a["chosen"][0]["score"]})
        if len(out) >= n:
            break
    return out


def clips_audio(series: str, character: str, clips: list[str], sr: int = REF_SR) -> np.ndarray:
    """A short sample of these clips of the character (what an alternative would sound like)."""
    lib = load(series)
    name = canonical(lib, character)
    if not name:
        raise NotFound("character_not_found", character)
    by = {x["id"]: x for c in lib["characters"].values() for x in c["clips"]}  # a given voice: another character's clips
    missing = [k for k in clips if k not in by]
    if missing:
        raise NotFound("clip_not_found", missing[0])
    pieces = [load_audio(lib_dir(series) / by[k]["file"], sr) for k in clips]
    return cb.assemble_bank([p for p in pieces if len(p)], sr)[: int(10.5 * sr)]


def lock(series: str, character: str, locked: bool) -> list[str] | None:
    """"Keep this voice": pin the clips of the current reference, so new episodes never pick another one (and the
    GPU uses it for every line of the character). Unlocking returns to the automatic choice."""
    lib = load(series)
    name = canonical(lib, character)
    if not name:
        raise NotFound("character_not_found", character)
    c = lib["characters"][name]
    if not locked:
        c["reference"] = None
        c.pop("borrowed", None)  # back to the automatic choice
    elif c.get("borrowed"):
        return None  # a given voice is kept anyway
    else:
        chosen = [r["clip"]["id"] for r in analyse(lib)[name]["chosen"]]
        if not chosen:
            raise ValueError("There is no voice of this character to keep yet.")
        c["reference"] = chosen
    save(lib)
    return c["reference"]


# ------------------------------------------------------------------ choosing
def _unit(e) -> np.ndarray:
    v = np.asarray(e, dtype=np.float64)
    return v / (np.linalg.norm(v) + 1e-9)


def _quality(x: dict, sim: float) -> float:
    return (2.5 * sim + 0.5 * min(x["seconds"], 4.0) + float(np.clip(x["snr_db"], 0, 25)) / 12
            + float(np.clip(x["floor_db"], 0, 40)) / 16 - (1.5 if "!" in (x.get("text") or "") else 0))


def analyse(lib: dict) -> dict[str, dict]:
    """Per character: centroid, the clips ranked best first (with score), the reference and why there is none."""
    cents = {}
    for n, c in lib["characters"].items():
        E = [_unit(x["emb"]) for x in c["clips"] if x.get("emb")]
        if E:
            cents[n] = cb.centroid(np.array(E), np.array([min(4.0, x["seconds"]) for x in c["clips"] if x.get("emb")]))
    solid = {n: v for n, v in cents.items() if len(lib["characters"][n]["clips"]) >= 3}
    out = {}
    for n, c in lib["characters"].items():
        ranked = []
        for x in c["clips"]:
            sim = float(_unit(x["emb"]) @ cents[n]) if x.get("emb") and n in cents else 0.0
            near = max((float(_unit(x["emb"]) @ v) for m, v in solid.items() if m != n), default=-1.0) if x.get("emb") else -1.0
            ranked.append({"clip": x, "sim": sim, "other": near > sim - cb.OTHER_MARGIN, "q": _quality(x, sim)})
        ranked.sort(key=lambda r: -r["q"])
        top = max((r["q"] for r in ranked), default=1.0) or 1.0
        for r in ranked:
            r["score"] = round(max(0.0, r["q"] / top), 2)
        picked = c.get("reference")
        if picked:
            by = {r["clip"]["id"]: r for r in ranked}
            chosen = [by[k] for k in picked if k in by]
        else:
            chosen, total = [], 0.0
            for bar, enough in ((0.6, cb.MIN_S), (0.5, 4.0), (0.45, cb.MIN_BANK_S)):
                for r in ranked:
                    if total >= cb.MIN_S or (bar < 0.6 and total >= enough):
                        break
                    s = r["clip"]["seconds"]
                    if r in chosen or r["other"] or r["sim"] < bar or (total + s > cb.MAX_S and chosen):
                        continue
                    chosen.append(r)
                    total += min(s, cb.MAX_S) + cb.GAP_S
        secs = round(sum(r["clip"]["seconds"] for r in chosen), 1)
        if not picked and secs < cb.MIN_BANK_S:
            chosen = []
        all_s = sum(x["seconds"] for x in c["clips"])
        eps = len({x.get("stem") or x["episode"] for x in c["clips"]})
        warning = None
        if not chosen:
            warning = (f"no good voice reference yet: only {all_s:.1f} s of clean speech in {eps} episode(s); "
                       "its lines keep their own clip as the voice until more episodes are dubbed") if all_s < cb.MIN_BANK_S + 0.5 else \
                      (f"no good voice reference: the {len(c['clips'])} clean clips do not sound alike enough "
                       "(maybe two characters under one name)")
        out[n] = {"centroid": cents.get(n), "ranked": ranked, "chosen": chosen, "seconds": secs if chosen else 0.0,
                  "warning": warning, "auto": not picked}
    return out


def _prune(c: dict) -> None:
    """Keep the best clips, at most MAX_CHAR_S (the user's reference clips always stay)."""
    tmp = {"characters": {"x": c}}
    ranked = analyse(tmp)["x"]["ranked"]
    keep, total = [], 0.0
    pinned = set(c.get("reference") or [])
    for r in ranked:
        x = r["clip"]
        if x["id"] in pinned or total + x["seconds"] <= MAX_CHAR_S:
            keep.append(x)
            total += x["seconds"]
    c["clips"] = sorted(keep, key=lambda x: (x["episode"], x["t"]))


def _drop_unused_files(lib: dict) -> None:
    d = lib_dir(lib["series"]) / "clips"
    used = {x["file"] for c in lib["characters"].values() for x in c["clips"]}
    for f in d.glob("*.flac") if d.exists() else []:
        if f"clips/{f.name}" not in used:
            f.unlink()


def quality(seconds: float) -> str:
    return "good" if seconds >= cb.MIN_S else "usable" if seconds >= cb.MIN_BANK_S else "none"


def voices(series: str) -> list[dict]:
    """GET /v1/series/{id}/voices characters, the most clips first."""
    lib = load(series)
    an = analyse(lib)
    out = []
    for n, c in lib["characters"].items():
        a = an[n]
        ref = {"clips": [r["clip"]["id"] for r in a["chosen"]], "seconds": a["seconds"],
               "quality": quality(a["seconds"]) if a["chosen"] else "none", "auto": a["auto"]}
        inref = set(ref["clips"])
        out.append({"name": n, "aliases": c.get("aliases", []), "clips": len(c["clips"]), "locked": bool(c.get("reference")),
                    "given": c.get("borrowed"),
                    "episodes": len({x.get("stem") or x["episode"] for x in c["clips"]}),
                    "seconds": round(sum(x["seconds"] for x in c["clips"]), 1), "reference": ref, "warning": a["warning"],
                    "candidates": [{"id": r["clip"]["id"], "seconds": r["clip"]["seconds"], "text": r["clip"].get("text", ""),
                                    "episode": r["clip"]["episode"], "score": r["score"], "in_reference": r["clip"]["id"] in inref,
                                    "full_rate": bool(r["clip"].get("full_rate"))} for r in a["ranked"][:MAX_CANDIDATES]]})
    out.sort(key=lambda x: (-x["clips"], x["name"]))
    return out


# ------------------------------------------------------------------ audio
def load_audio(path: Path, sr: int) -> np.ndarray:
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1", "-ar", str(sr), "-f", "f32le", "-"],
                         check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def clip_path(series: str, clip_id: str) -> Path | None:
    lib = load(series)
    for c in lib["characters"].values():
        for x in c["clips"]:
            if x["id"] == clip_id:
                return lib_dir(series) / x["file"]
    return None


def reference_audio(series: str, character: str, sr: int = REF_SR) -> np.ndarray | None:
    lib = load(series)
    n = canonical(lib, character)
    if not n:
        raise NotFound("character_not_found", character)
    chosen = analyse(lib)[n]["chosen"]
    if not chosen:
        return None
    pieces = [load_audio(lib_dir(series) / r["clip"]["file"], sr) for r in sorted(chosen, key=lambda r: (r["clip"]["episode"], r["clip"]["t"]))]
    y = cb.assemble_bank([p for p in pieces if len(p)], sr)
    return y[: int(10.5 * sr)]


def wav_bytes(x: np.ndarray, sr: int) -> bytes:
    import io  # noqa: PLC0415

    b = io.BytesIO()
    sf.write(b, x, sr, format="WAV", subtype="PCM_16")
    return b.getvalue()


# ------------------------------------------------------------------ building
def add_clip(cdir: Path, series: str) -> dict[str, float]:
    """Add a dubbed clip's clean, audio-confirmed lines to the series' library (no GPU).
    Returns {character: seconds added}."""
    rp, jp = cdir / "results" / "report.json", cdir / "job" / "lines.json"
    voc_p, mix_p = cdir / "results" / "vocals.flac", cdir / "job" / "clip_audio.flac"
    if not (rp.exists() and jp.exists() and voc_p.exists() and mix_p.exists()):
        return {}
    rep = {x["id"]: x for x in json.loads(rp.read_text()).get("lines", [])}
    meta = json.loads(jp.read_text())
    episode, stem, start = meta.get("clip_id") or cdir.name, meta.get("stem") or cdir.name, float(meta.get("start") or 0)
    v16, m16 = se.load16k(voc_p), se.load16k(mix_p)
    n = min(len(v16), len(m16))
    voc, bg, sr = v16[:n], m16[:n] - v16[:n], se.SR
    lines, feats, embs, where = [], {}, {}, {}
    for ln in meta.get("lines", []):
        r = rep.get(ln["id"])
        ch = ln.get("character") or (r or {}).get("character")
        if not r or ln.get("skip") or r.get("skip") or not cb.is_character(ch):
            continue
        a, b = float(r.get("place", r["start"])), float(r.get("place_end", r["end"]))
        if b - a < cb.MIN_LINE_S:
            continue
        i0, i1 = int(a * sr), int(b * sr)
        feats[ln["id"]] = cb.features(voc[i0:i1], bg[i0:i1], sr)
        embs[ln["id"]] = EMBED(v16[i0:i1])
        where[ln["id"]] = (a, b)
        lines.append({**ln, "character": ch.strip(), "sub_text": ln.get("sub_text") or r.get("sub_text", "")})
    if not lines:
        return {}
    info, _ = cb.build(lines, feats, embs)
    by = {ln["id"]: ln for ln in lines}
    lib = load(series)
    d = lib_dir(series) / "clips"
    d.mkdir(parents=True, exist_ok=True)
    added: dict[str, float] = {}
    for c in info:
        for i in c.get("clean_lines", []):
            if embs.get(i) is None:
                continue
            name = canonical(lib, c["name"]) or c["name"]
            ch = lib["characters"].setdefault(name, {"aliases": [], "clips": [], "reference": None})
            a, b = where[i]
            t = round(start + a, 2)
            if any(x["stem"] == stem and abs(x["t"] - t) < SAME_TIME_S for cc in lib["characters"].values() for x in cc["clips"]):
                continue  # the same line from another job of this episode
            cid = "c_" + hashlib.sha1(f"{stem}:{t}".encode()).hexdigest()[:6]
            full = cdir / "results" / "library" / f"{i}.flac"
            if full.exists():
                shutil.copy2(full, d / f"{cid}.flac")
            else:
                sf.write(d / f"{cid}.flac", voc[int(a * sr):int(b * sr)], sr, format="FLAC", subtype="PCM_16")
            f = feats[i]
            ch["clips"].append({"id": cid, "episode": episode, "stem": stem, "t": t, "line": i, "text": by[i]["sub_text"],
                                "seconds": round(b - a, 2), "floor_db": round(f["floor_db"], 1), "snr_db": round(f["snr_db"], 1),
                                "level_db": round(f["level_db"], 1), "emb": [round(float(v), 5) for v in embs[i]],
                                "file": f"clips/{cid}.flac", "full_rate": full.exists(), "added": iso(now())})
            added[name] = round(added.get(name, 0.0) + b - a, 2)
    for c in lib["characters"].values():
        _prune(c)
    lib["last_used"] = iso(now())
    lib.setdefault("episodes", [])
    if episode not in lib["episodes"]:
        lib["episodes"].append(episode)
    save(lib)
    _drop_unused_files(lib)
    return added


def ship(series: str, job: Path) -> int:
    """Put the series' references into a job (job/library/: index.json + one wav per character). Returns the
    number of references; without a library nothing is written (the worker's cache keys stay as before M6)."""
    out = job / "library"
    shutil.rmtree(out, ignore_errors=True)
    if not exists(series):
        return 0
    lib = load(series)
    an = analyse(lib)
    chars, n = {}, 0
    out.mkdir(parents=True)
    for name, c in lib["characters"].items():
        a = an[name]
        e = {"aliases": c.get("aliases", []),
             "centroid": [round(float(v), 4) for v in a["centroid"]] if a["centroid"] is not None else None,
             "file": None, "seconds": 0.0, "clips": [r["clip"]["id"] for r in a["chosen"]],
             "snr_db": round(float(np.mean([r["clip"]["snr_db"] for r in a["chosen"]])), 1) if a["chosen"] else None}
        if c.get("reference") and a["chosen"]:
            e["always"] = True  # M7e: the user chose / kept this voice: the GPU uses it for every line of the character
        elif (src := c.get("borrowed")) and not a["chosen"]:
            e["borrowed"] = src  # a voice given earlier (too little speech of its own): the GPU uses it again
            kind, _, other = src.partition(":")
            if kind == "library" and other in lib["characters"] and (y := reference_audio(series, other)) is not None and len(y):
                f = f"{slug(name) or 'voice'}.wav"
                sf.write(out / f, y, REF_SR, subtype="PCM_16")
                e.update(file=f, seconds=round(len(y) / REF_SR, 2))
                n += 1
            chars[name] = e
            continue
        if a["chosen"]:
            y = reference_audio(series, name)
            if y is not None and len(y):
                f = f"{slug(name) or 'voice'}.wav"
                sf.write(out / f, y, REF_SR, subtype="PCM_16")
                e.update(file=f, seconds=round(len(y) / REF_SR, 2))
                n += 1
        chars[name] = e
    digest = hashlib.sha1(json.dumps(chars, sort_keys=True).encode()).hexdigest()[:16]
    (out / "index.json").write_text(json.dumps({"series": series, "version": VERSION, "digest": digest,
                                                 "characters": chars}, ensure_ascii=False, indent=1))
    lib["last_used"] = iso(now())
    save(lib)
    return n

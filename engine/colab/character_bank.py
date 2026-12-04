"""One voice per character: lines are grouped by character name (subtitle file or Gemini), and each
character gets a single 6-10 s reference made of their cleanest, calmest, longest lines of the whole
episode. Only clean lines (little music/noise left in the voice after separation) whose audio sounds like the
character and not like another one are used; with less than 3 s of those the character gets a
warning and its lines keep their own clip. The voice embeddings only raise flags; they never move a line.

Numpy only (the worker and tests share it)."""

from __future__ import annotations

import re

import numpy as np

VERSION = 1
MIN_S, MAX_S, GAP_S = 6.0, 10.0, 0.2
MIN_BANK_S = 3.0  # with less clean, confirmed speech than this, lines keep their own clip (and a warning)
# Clean = little music/noise LEFT IN THE SEPARATED VOICE: the quiet instants between syllables stay quiet (floor).
# A loud arena or music behind the voice is fine as long as separation removed it; only a voice buried far
# under the background (separation then leaves artefacts) is never a reference either.
CLEAN_FLOOR_DB, MIN_SNR_DB = 15.0, -3.0
OTHER_MARGIN = 0.05  # a reference line must sound more like its character than like any other one
MIN_LINE_S = 0.7
# a line is flagged when it is far from its own character AND clearly nearer to another one
FLAG_OWN, FLAG_OTHER, FLAG_MARGIN, FLAG_MIN_S = 0.25, 0.40, 0.25, 1.0
GENERIC = re.compile(r"^(unknown|.*\d+)$|^(spectators?|crowd|fans?|audience|everyone|all|voices?|passers?-?by)$", re.I)


def is_character(name: str | None) -> bool:
    """A character with one voice, or an unnamed minor speaker ("Spectator 1")?"""
    return bool(name) and not GENERIC.match(name.strip())


def _db(x: float) -> float:
    return 20 * float(np.log10(x + 1e-9))


def features(v: np.ndarray, bg: np.ndarray, sr: int) -> dict:
    """Cleanliness and effort of one line (mono voice and background)."""
    n = int(0.02 * sr)
    k = max(1, len(v) // n)
    e = np.sqrt(np.mean(v[: k * n].reshape(k, n) ** 2, axis=1)) if len(v) >= n else np.array([0.0])
    lvl = float(np.sqrt(np.mean(np.sort(e)[len(e) // 2 :] ** 2)))  # level while speaking
    sp = np.abs(np.fft.rfft(v * np.hanning(len(v)))) ** 2 if len(v) else np.zeros(1)
    f = np.fft.rfftfreq(len(v), 1 / sr) if len(v) else np.zeros(1)
    band = lambda a, b: float(sp[(f >= a) & (f < b)].sum()) + 1e-12  # noqa: E731
    return {"dur": len(v) / sr, "level_db": _db(lvl),
            "snr_db": _db(lvl) - _db(float(np.sqrt(np.mean(bg**2))) if len(bg) else 0.0),
            # speech has silent instants between syllables; a crowd behind it fills them
            "floor_db": _db(lvl) - _db(float(np.percentile(e, 8))),
            # shouting moves energy from the fundamental into 1-4 kHz
            "tilt_db": 10 * float(np.log10(band(1000, 4000) / band(80, 1000)))}


def centroid(E: np.ndarray, w: np.ndarray) -> np.ndarray:
    """Voice of a group that may contain wrong lines: grow from the most typical line."""
    S = E @ E.T
    c = E[int(np.argmax((S * w[None, :]).sum(1)))]
    for _ in range(5):
        s = E @ c
        keep = s >= np.quantile(s, 0.4)
        c = (E[keep] * w[keep, None]).sum(0)
        c /= np.linalg.norm(c) + 1e-9
    return c


def build(lines: list[dict], feats: dict[int, dict], embs: dict[int, np.ndarray | None]) -> tuple[list[dict], list[dict]]:
    """lines: dicts with id, character, dub/sub text, confidence. Returns (characters, flags):
    characters = [{name, lines, seconds, bank_lines, consistency, ...}]."""
    groups: dict[str, list[dict]] = {}
    for l in lines:
        groups.setdefault(l["character"].strip(), []).append(l)
    unit = {i: e / (np.linalg.norm(e) + 1e-9) for i, e in embs.items() if e is not None}
    info, cents = [], {}
    for name, ms in groups.items():
        typical = [l for l in ms if l["id"] in unit and l.get("character_confidence") != "low"]
        ids = [l["id"] for l in typical] or [l["id"] for l in ms if l["id"] in unit]
        if ids:
            cents[name] = centroid(np.array([unit[i] for i in ids]), np.array([min(4.0, feats[i]["dur"]) for i in ids]))
    solid = {n: c for n, c in cents.items() if sum(l["id"] in unit for l in groups[n]) >= 3}
    for name, ms in groups.items():
        ids = [l["id"] for l in ms if l["id"] in unit]
        lv = float(np.median([feats[l["id"]]["level_db"] for l in ms]))
        tl = float(np.median([feats[l["id"]]["tilt_db"] for l in ms]))
        cand, noisy, other = [], [], []
        for l in ms:
            i, f = l["id"], feats[l["id"]]
            if i not in unit or f["dur"] < MIN_LINE_S:
                continue
            if f["floor_db"] < CLEAN_FLOOR_DB or f["snr_db"] < MIN_SNR_DB:
                noisy.append(i)  # music or noise under the voice: it would end up in every line's timbre
                continue
            sim = float(unit[i] @ cents[name])
            near = max((float(unit[i] @ c) for n, c in solid.items() if n != name), default=-1.0)
            if near > sim - OTHER_MARGIN:
                other.append(i)  # the audio does not confirm it is this character
                continue
            text = l.get("sub_text", "")
            shout = f["level_db"] > lv + 4 or f["tilt_db"] > tl + 6 or "!" in text
            score = (2.5 * sim + 0.5 * min(f["dur"], 4.0) + float(np.clip(f["snr_db"], 0, 25)) / 12
                     + float(np.clip(f["floor_db"], 0, 40)) / 16 - 0.12 * max(0.0, f["level_db"] - lv)
                     - 0.08 * max(0.0, f["tilt_db"] - tl) - (2.0 if shout else 0) - (2.0 if f["snr_db"] < 6 else 0)
                     - (1.5 if f["floor_db"] < 15 else 0)
                     - (0.7 if re.search(r"\b([A-Za-z]{1,3})-\1|[…—]|--", text, re.I) else 0)
                     - (1.5 if l.get("group") else 0)
                     - (1.5 if l.get("character_confidence") in ("medium", "low", "manual") else 0)
                     - (4.0 if sim < 0.3 and len(ids) > 2 else 0))
            cand.append((score, sim, i, shout))
        cand.sort(reverse=True)
        # Never blend two people: only lines that really sound like the character. The bar is
        # lowered only while there is too little speech, and a short pure reference beats a
        # longer mixed one.
        chosen, total = [], 0.0
        for bar, enough in ((0.6, MIN_S), (0.5, 4.0), (0.45, MIN_BANK_S)):
            for sc, sim, i, shout in cand:
                if total >= MIN_S or (bar < 0.6 and total >= enough):
                    break
                if i in chosen or sim < bar or (total + feats[i]["dur"] > MAX_S and chosen):
                    continue
                chosen.append(i)
                total += min(feats[i]["dur"], MAX_S) + GAP_S
        clean_s = sum(feats[i]["dur"] for i in chosen)
        warning = None
        if clean_s < MIN_BANK_S:
            spoken = sum(feats[l["id"]]["dur"] for l in ms)
            short = sum(feats[l["id"]]["dur"] < MIN_LINE_S for l in ms)
            why = [f"{len(noisy)} with music or noise left in the voice" if noisy else "",
                   f"{len(other)} that sound like someone else" if other else "",
                   f"{short} too short to use" if short else ""]
            why = [w for w in why if w]
            warning = (f"no good voice reference: only {spoken:.1f} s of speech" if spoken < MIN_BANK_S + 0.5 else
                       f"no good voice reference: only {clean_s:.1f} s of clean speech that sounds like the character"
                       + (f" (of {len(ms)} lines: {', '.join(why)})" if why else ""))
            warning += "; its lines keep their own clip as the voice"
        info.append({"name": name, "lines": [l["id"] for l in ms], "seconds": round(sum(feats[l["id"]]["dur"] for l in ms), 2),
                     "bank_lines": sorted(chosen) if clean_s >= MIN_BANK_S else [], "bank_warning": warning,
                     "excluded_noisy": noisy, "excluded_other_voice": other,
                     "bank_shouted": [i for _, _, i, sh in cand if sh and i in chosen],
                     "clean_lines": [i for _, _, i, _ in cand],  # clean + confirmed: the voice library's candidates
                     "voice_match": {l["id"]: round(float(unit[l["id"]] @ cents[name]), 3) for l in ms
                                     if l["id"] in unit and name in cents}})
        vm = list(info[-1]["voice_match"].values())
        info[-1]["jp_consistency"] = round(float(np.median(vm)), 3) if len(vm) > 1 else None
    flags = []
    solid = {n: c for n, c in cents.items() if sum(i in unit for i in (l["id"] for l in groups[n])) >= 4}  # flags: stricter
    for name, ms in groups.items():
        for l in ms:
            i = l["id"]
            if i not in unit or feats[i]["dur"] < FLAG_MIN_S or name not in cents or len(ms) < 3:
                continue
            own = float(unit[i] @ cents[name])
            near = max(((float(unit[i] @ c), n) for n, c in solid.items() if n != name), default=(0.0, None))
            if own < FLAG_OWN and near[0] >= FLAG_OTHER and near[0] > own + FLAG_MARGIN:
                flags.append({"line": i, "type": "voice does not match the character", "character": name,
                              "similarity": round(own, 3), "sounds_like": near[1], "sounds_like_similarity": round(near[0], 3),
                              "text": l.get("sub_text", "")})
    info.sort(key=lambda s: -len(s["lines"]))
    return info, sorted(flags, key=lambda f: f["line"])


def assemble_bank(pieces: list[np.ndarray], sr: int) -> np.ndarray:
    """Join the lines at one common level, so no single line dominates the reference."""
    out = []
    ref = float(np.median([np.sqrt(np.mean(p**2)) + 1e-9 for p in pieces]))
    for p in pieces:
        g = float(np.clip(ref / (np.sqrt(np.mean(p**2)) + 1e-9), 0.4, 2.5))
        x, n = p * g, min(int(0.02 * sr), len(p) // 2)
        ramp = np.linspace(0, 1, n, dtype=np.float32)[:, None] if p.ndim == 2 else np.linspace(0, 1, n, dtype=np.float32)
        x[:n] *= ramp
        x[len(x) - n :] *= ramp[::-1]
        out += [x, np.zeros((int(GAP_S * sr), *p.shape[1:]), dtype=np.float32)]
    y = np.concatenate(out[:-1])
    return y / max(1.0, float(np.abs(y).max()) / 0.95)

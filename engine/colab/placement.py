"""Where every English line goes in the mix, so that no speech is ever cut. Numpy only,
used by the worker and by the Mac re-mix.

A line may run into the silence after it. If it would run into the next dubbed line:
1. the next line starts a little later (up to MAX_SHIFT),
2. the line is sped up, never beyond TEMPO_CAP in total,
3. the line starts a little earlier when there is silence before it (up to MAX_EARLY),
4. whatever is left is an overlap: both voices stay audible. Nothing is ever cut."""

from __future__ import annotations

import re
from difflib import SequenceMatcher

import numpy as np

VERSION = 3  # 2: tail kept down to -45 dBFS + 100 ms; ending check by Whisper. 3: borrow up to 0.4 s before, 1.15x
MAX_SHIFT, MAX_EARLY, GAP, TEMPO_CAP = 0.150, 0.400, 0.03, 1.15  # = kodama_engine.clarity BORROW_S / TTS_SPEEDUP
LEAD_PAD, TAIL_PAD = 0.02, 0.10  # silence kept before / after the audible speech
TAIL_FLOOR_DBFS = -45.0  # the tail is only trimmed where it is quieter than this
LOUD_END_REL_DB, LOUD_END_DBFS = -12.0, -35.0  # 'ends loud': last 30 ms near the line's speech level


def anchor(ln: dict) -> float:
    """Where the Japanese voice starts. If voice detection already found speech at the very
    edge of its search window, that is the previous line still talking: use the subtitle."""
    p, w = ln["place"], ln.get("vad_window")
    if w is not None and p - w < 0.04 and ln["start"] > p:
        return min(ln["start"], ln.get("place_end", ln["start"]))
    return p


def plan(lines: list[dict], floor: dict[int, float] | None = None) -> dict[int, dict]:
    """lines: [{id, place, len, stretch}] with len = audible length of the finished line
    (None if not generated yet) and stretch = tempo already applied. floor: earliest allowed
    start per line (a chunk border). Returns {id: {start, speed, len, shift_ms, overlap_ms}}."""
    floor = floor or {}
    L = sorted(lines, key=lambda l: (l["place"], l["id"]))
    out: dict[int, dict] = {}
    prev_end = -1.0
    for k, l in enumerate(L):
        p, n = l["place"], l.get("len") or 0.0
        late = min(MAX_SHIFT, max(0.0, prev_end + GAP - p))  # make room for the line before
        start, speed = p + late, 1.0
        if k + 1 < len(L):
            limit = L[k + 1]["place"] + MAX_SHIFT - GAP
            room = max(0.05, limit - start)
            if n > room:
                speed = min(max(1.0, TEMPO_CAP / max(0.5, l.get("stretch") or 1.0)), n / room)
            over = start + n / speed - limit
            if over > 0 and late == 0:
                start -= min(over, MAX_EARLY, max(0.0, p - max(prev_end + GAP, floor.get(l["id"], 0.0))))
        start = max(start, floor.get(l["id"], -1e9))
        out[l["id"]] = {"start": round(start, 4), "speed": round(speed, 4), "len": round(n / speed, 4),
                        "shift_ms": round((start - p) * 1000), "overlap_ms": 0}
        if k:
            o = out[L[k - 1]["id"]]
            o["overlap_ms"] = max(0, round((o["start"] + o["len"] - start) * 1000))
        prev_end = start + n / speed
    return out


def speech_bounds(x: np.ndarray, sr: int) -> tuple[int, int, dict]:
    """Audible speech inside a generated line: (first, last) sample, with leading/trailing
    silence and breaths left out. A breath is noisy and quiet; speech is tonal or loud.
    Unvoiced word starts/ends (s, f, h, t) are kept by the margins around voiced speech."""
    m = x.mean(axis=1) if x.ndim == 2 else x
    hop = max(1, int(0.01 * sr))
    n = len(m) // hop
    if n < 3:
        return 0, len(m), {"lead_ms": 0, "tail_ms": 0}
    fr = m[: n * hop].reshape(n, hop)
    e = np.sqrt((fr**2).mean(axis=1)) + 1e-9
    ref = float(np.percentile(e, 95))
    db = 20 * np.log10(e / ref)
    w = np.hanning(min(4 * hop, len(m)))
    pad = np.concatenate([m, np.zeros(len(w))])
    spec = [np.abs(np.fft.rfft(pad[i * hop : i * hop + len(w)] * w)) + 1e-9 for i in range(n)]
    flat = np.array([np.exp(np.mean(np.log(s))) / np.mean(s) for s in spec])
    voiced = (db > -25) & (flat < 0.3)
    loud = db > -40
    if not voiced.any():
        return 0, len(m), {"lead_ms": 0, "tail_ms": 0}
    v0, v1 = int(np.argmax(voiced)), n - 1 - int(np.argmax(voiced[::-1]))
    a = v0
    while a > 0 and loud[a - 1] and v0 - a < 15:  # up to 150 ms of unvoiced word onset
        a -= 1
    # the tail is never cut while it is above -45 dBFS (word endings and decay), then 100 ms more
    above = np.nonzero(20 * np.log10(e) > TAIL_FLOOR_DBFS)[0]
    b = max(v1, int(above[-1]) if len(above) else v1)
    s0 = max(0, a * hop - int(LEAD_PAD * sr))
    s1 = min(len(m), (b + 1) * hop + int(TAIL_PAD * sr))
    return s0, s1, {"lead_ms": round(1000 * s0 / sr), "tail_ms": round(1000 * (len(m) - s1) / sr),
                    "ends_loud": ends_loud(m, sr)}


def ends_loud(x: np.ndarray, sr: int) -> bool:
    """The audio's last 30 ms are still near the line's speech level (and not quiet in
    absolute terms): the voice may have been stopped mid-word. Only a hint: a held vowel
    also ends loud, so the worker confirms with Whisper before calling a line cut."""
    m = x.mean(axis=1) if x.ndim == 2 else x
    hop = max(1, int(0.01 * sr))
    n = len(m) // hop
    if n < 10:
        return False
    e = np.sqrt((m[: n * hop].reshape(n, hop) ** 2).mean(axis=1)) + 1e-9
    end = float(e[-3:].max())
    return 20 * np.log10(end / np.percentile(e, 95)) > LOUD_END_REL_DB and 20 * np.log10(end) > LOUD_END_DBFS


def _words(t: str) -> list[str]:
    return re.findall(r"[a-z0-9']+", t.lower().replace("’", "'"))


def last_word_heard(text: str, heard: str) -> bool:
    """Is the line's last word among the last 3 words Whisper heard (fuzzy: names and
    contractions are often spelled differently)?"""
    want, got = _words(text), _words(heard)
    if not want:
        return True
    w = want[-1].strip("'")
    for h in got[-3:]:
        h = h.strip("'")
        if h == w or (len(w) > 3 and SequenceMatcher(None, w, h).ratio() >= 0.7):
            return True
    return False

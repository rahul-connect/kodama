"""Name pronunciation check helpers (pure Python, used by the Colab worker).

heard_ok(name, transcript): did Whisper hear the name (fuzzy, romanisation-tolerant)?
respellings(name): rule-based romaji -> English-reader spellings, NO hyphens or
spaces, most conservative first (e.g. Sawamura -> Sawamoora -> Sahwahmoorah).
"""

from __future__ import annotations

import re
from difflib import SequenceMatcher

MATCH_THRESHOLD = 0.88  # 'Samura' for Sawamura (0.86) must count as misheard


def _canon(s: str) -> str:
    """Collapse spelling variants of the same sound: Sendou/Sendo/Sendoh, Ryuuhei/Ryuhei..."""
    s = re.sub(r"[^a-z]", "", s.lower())
    for a, b in (("ou", "o"), ("oh", "o"), ("oo", "u"), ("uu", "u"), ("ee", "i"), ("ii", "i"), ("ay", "ei"),
                 ("ah", "a"), ("aa", "a"), ("tch", "ch"), ("ck", "k"), ("c", "k"), ("w", "w")):
        s = s.replace(a, b)
    return re.sub(r"(.)\1+", r"\1", s)


def heard_ok(name: str, transcript: str) -> tuple[bool, str]:
    """(ok, closest heard word(s)). Compares against single words and word pairs."""
    words = [re.sub(r"'s$", "", w) for w in re.findall(r"[A-Za-z']+", transcript)]  # "Ippo's" -> "Ippo"
    cands = words + [a + b for a, b in zip(words, words[1:])]
    target = _canon(name)
    best, best_w = 0.0, ""
    for w in cands:
        r = SequenceMatcher(None, target, _canon(w)).ratio()
        if r > best:
            best, best_w = r, w
    return best >= MATCH_THRESHOLD, best_w


def _cap(src: str, out: str) -> str:
    return out[:1].upper() + out[1:] if src[:1].isupper() else out


def respellings(name: str, max_n: int = 3) -> list[str]:
    """Romaji -> spellings an English TTS reads closer to the Japanese. No hyphens/spaces."""
    n = name.lower()
    steps = []
    # 1. long vowels / diphthongs written the English way
    s1 = n
    for a, b in (("ou", "oh"), ("uu", "oo"), ("ei", "ay"), ("ryu", "ryoo"), ("kyu", "kyoo"), ("shu", "shoo"),
                 ("chu", "choo"), ("tsu", "tsoo")):
        s1 = s1.replace(a, b)
    s1 = re.sub(r"o$", "oh", s1)
    steps.append(s1)
    # 2. + every remaining short u -> oo, final i -> ee, final e -> eh
    s2 = re.sub(r"(?<![o])u(?!u)", "oo", s1)
    s2 = re.sub(r"ooo+", "oo", s2)
    s2 = re.sub(r"e$", "eh", s2)
    s2 = re.sub(r"i$", "ee", s2)
    steps.append(s2)
    # 3. + open 'a' -> 'ah' before a consonant, 'i' -> 'ee' before a consonant
    s3 = re.sub(r"a(?=[bcdfgjkmnprstwz])", "ah", s2)
    s3 = re.sub(r"i(?=[bcdfgjkmnprstwz])", "ee", s3)
    steps.append(s3)
    out: list[str] = []
    for s in steps:
        if s != n and s not in out:
            out.append(s)
    return [_cap(name, s) for s in out[:max_n]]


RETRY_BELOW = 0.70  # a name heard correctly less often than this gets new respellings tested
RETRY_MIN_TRIES = 4  # ...once there is enough evidence (2/3 is not a verdict)


def variants(name: str, exclude=(), max_n: int = 4, pool: int = 8) -> list[str]:
    """New TTS spellings to test (no hyphens/spaces): the rule-based respellings, then
    one change at a time (a->ah, i->ee, u->oo, e->eh, o->oh, h between two vowels).
    At most `pool` spellings per name exist, so retries stop once all are tried."""
    n = name.lower()
    out = [s.lower() for s in respellings(name, 9)]
    forms = {"a": "ah", "i": "ee", "u": "oo", "e": "eh", "o": "oh"}
    for i, ch in enumerate(n):
        if ch in forms and n[i - 1 : i] != ch and n[i + 1 : i + 2] != ch and n[i + 1 : i + 2] != "h":
            out.append(n[:i] + forms[ch] + n[i + 1 :])
        if ch in forms and n[i + 1 : i + 2] in forms and n[i + 1] != ch:
            out.append(n[: i + 1] + "h" + n[i + 1 :])
    uniq: list[str] = []
    for s in out:
        if s != n and s not in uniq and not re.search(r"(.)\1\1", s):
            uniq.append(s)
    seen = {e.lower() for e in exclude}
    return [_cap(name, s) for s in uniq[:pool] if s not in seen][:max_n]


def pass_rate(v) -> float:
    """Share of tries Whisper heard the name, smoothed ((ok+1)/(n+2)) so that one lucky
    1/1 does not beat 8/11."""
    return (v[0] + 1) / (v[1] + 2)


def best_spelling(votes: dict, current: str) -> str:
    """Spelling with the highest pass rate (ties: more passes, then the current one, so a
    tie never regenerates lines). No spelling ever heard correctly -> keep the current one."""
    ok = [s for s, v in votes.items() if v[0] > 0]
    if not ok:
        return current
    return max(ok, key=lambda s: (round(pass_rate(votes[s]), 6), votes[s][0], s == current))


def needs_retry(name: str, votes: dict, pick: str) -> bool:
    v = votes.get(pick, [0, 0])
    return v[1] >= RETRY_MIN_TRIES and v[0] / v[1] < RETRY_BELOW and bool(variants(name, exclude=votes))


if __name__ == "__main__":
    for nm in ("Sawamura", "Ryuhei", "Makunouchi", "Sendo", "Takamura", "Kamogawa", "Ippo", "Nagoya"):
        print(nm, respellings(nm))
    print(heard_ok("Sawamura", "Samura from Nagoya"), heard_ok("Sendo", "Hey Sendou!"),
          heard_ok("Makunouchi", "Oh, Makunoji!"), heard_ok("Ryuhei", "I am Ryohei Sobamura"))

"""Text sent to the voice model (never subtitles / dub_text). Pure Python, shared by
prepare and the worker: verified name respellings + TTS-friendly stammers."""

from __future__ import annotations

import re
from difflib import SequenceMatcher

# "Th-There", "F-F-Four", "I-I'm": short prefix(es), hyphen, word starting with the prefix
_TOKEN = re.compile(r"\b((?:[A-Za-z]{1,3}-)+)([A-Za-z]+(?:['’][A-Za-z]+)*)")
_NOT_STAMMER = {"re", "co", "de", "un"}  # re-read, co-conspirator (lower-case prefixes)
FORMS = ("spaced", "repeat", "plain")  # "Th... there" -> "There, there" -> "There"
_DIGITS = dict(zip("0 1 2 3 4 5 6 7 8 9 10".split(),
                   "zero one two three four five six seven eight nine ten".split()))


def _parts(m: re.Match) -> list[str] | None:
    parts, word = m.group(1).rstrip("-").split("-"), m.group(2)
    for p in parts:
        if not word.lower().startswith(p.lower()):
            return None
        if p.lower() == word.lower() and len(p) > 1:  # bye-bye, so-so, no-no
            return None
        if p in _NOT_STAMMER:
            return None
    return parts


def stammers(text: str) -> list[tuple[str, str]]:
    """[(token as written, word)], e.g. [("Th-There", "There")]."""
    return [(m.group(0), m.group(2)) for m in _TOKEN.finditer(text) if _parts(m)]


def build(text: str, spell: dict[str, str] | None = None, forms: dict[str, str] | None = None) -> str:
    spell, forms = spell or {}, forms or {}

    def sub(m: re.Match) -> str:
        parts = _parts(m)
        if not parts:
            return m.group(0)
        word = m.group(2)
        keep = word in spell or re.match(r"I(['’]|$)", word)
        low = word if keep else word[:1].lower() + word[1:]
        cap = word[:1].upper() + word[1:] if parts[0][:1].isupper() else word
        form = forms.get(m.group(0).lower(), "spaced")
        if form == "plain":
            return cap
        if form == "repeat":
            return f"{cap}, {low}"
        return "... ".join([parts[0], *[p if keep else p.lower() for p in parts[1:]], low])

    t = _TOKEN.sub(sub, strip_quotes(text))
    for name, sp in spell.items():
        if sp and sp != name:
            t = re.sub(rf"\b{re.escape(name)}\b", lambda _: sp, t)
    return t


def strip_quotes(text: str) -> str:
    """Quote marks make the voice model pause or misread; apostrophes stay (don't, fightin')."""
    t = re.sub(r"[\"“”„‟«»「」『』]", "", text)
    t = re.sub(r"(?<!\w)['‘](\w[^'‘’]*(?:['’]\w[^'‘’]*)*)['’](?!\w)", r"\1", t)
    return re.sub(r"\s+", " ", t).strip() or text


def names_in(text: str, names) -> list[str]:
    return [n for n in names if re.search(rf"\b{re.escape(n)}\b", text)]


_IRREGULAR = {"won't": "will not", "can't": "can not", "cannot": "can not", "shan't": "shall not", "ain't": "is not",
              "let's": "let us", "gonna": "going to", "wanna": "want to", "gotta": "got to", "kinda": "kind of",
              "sorta": "sort of", "'cause": "because", "cause": "because", "okay": "ok", "'em": "them"}
# "he's" is he is / he has and "I'd" is I would / I had: both readings count as the same
_ENDINGS = (("n't", " not"), ("'m", " am"), ("'re", " are"), ("'ve", " have"), ("'ll", " will"), ("'s", " is"), ("'d", " would"))
_SAME = {"has": "is", "had": "would"}


def _expand(w: str) -> list[str]:
    w = _IRREGULAR.get(w, w)
    if " " not in w:
        for end, full in _ENDINGS:
            if w.endswith(end) and len(w) > len(end):
                w = w[: -len(end)] + full
                break
    return [_SAME.get(x, x) for x in w.replace("'", "").split()]


def _words(t: str) -> list[str]:
    """Comparable words: lower case, no punctuation, contractions written out, digits as words."""
    t = t.lower().replace("’", "'").replace("‘", "'")
    raw = re.findall(r"'?[a-z]+(?:'[a-z]+)*|\d+", t)
    return [x for w in raw for x in ([_DIGITS[w]] if w in _DIGITS else _expand(w if w in _IRREGULAR else w.lstrip("'")))]


def stammer_heard_ok(dub_text: str, heard: str, names=()) -> bool:
    """Did Whisper hear every stammered WORD, with no unrelated word in its place
    ("Thursday are four of them" fails; "Th there are..." and "There are..." pass)?
    It cannot tell a spoken letter name from a stammered sound when both are written "F four"."""
    found = stammers(dub_text)
    if not found:
        return True
    plain = dub_text
    for tok, word in found:
        plain = plain.replace(tok, word)
    name_words = {w for n in names for w in _words(n)}
    # a stammered sound glued to the word before it ("That s-sounds" heard as "That's... sounds")
    for tok, _ in found:
        for p in tok.split("-")[:-1]:
            heard = re.sub(rf"\b([A-Za-z]+)['’]{re.escape(p)}\b(?=\W+{re.escape(p)})", rf"\1 {p}", heard, flags=re.I)
    ref, hyp = _words(plain), _words(heard)
    prefixes = {p.lower() for tok, _ in found for p in tok.split("-")[:-1]}
    # stammered names are judged by the (fuzzy) name check, not here
    targets = [w for _, word in found for w in _words(word) if w not in name_words]
    for w in targets:
        if hyp.count(w) < 1:
            return False
    extra = [w for w in hyp if w not in ref and w not in prefixes]
    extra = [w for w in extra if not any(SequenceMatcher(None, w, r).ratio() >= 0.8 for r in ref)]
    allowed = sum(w in name_words for w in ref)  # Whisper may misspell names
    return len(extra) <= allowed

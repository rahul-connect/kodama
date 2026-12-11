"""M7e: translation style per series (honorifics, register, strong language), kept in the series glossary
(`glossary/<series>.json` "style"). Used by the dub-script prompt (adapt.py) and by re-adapted lines (quickfix).
The default style is what Kodama always did, so its prompt (and every cache key) is unchanged."""
from __future__ import annotations

import re

from .. import glossary

DEFAULT = {"honorifics": "drop", "register": "casual", "language": "mild"}
CHOICES = {"honorifics": ("drop", "keep"), "register": ("casual", "formal"), "language": ("mild", "strong")}
HONORIFIC = re.compile(r"-(kun|san|chan|sama|senpai|sensei|dono)\b", re.I)


class BadStyle(ValueError):
    pass


def clean(style: dict | None) -> dict:
    s = dict(DEFAULT)
    for k, v in (style or {}).items():
        if k in CHOICES and v in CHOICES[k]:
            s[k] = v
    return s


def check(body: dict) -> dict:
    if not isinstance(body, dict):
        raise BadStyle("The style must be an object.")
    for k, v in body.items():
        if k not in CHOICES:
            raise BadStyle(f"Unknown style setting \"{k}\" (use {', '.join(CHOICES)}).")
        if v not in CHOICES[k]:
            raise BadStyle(f"{k} must be {' or '.join(CHOICES[k])}.")
    return body


def get(series: str) -> dict:
    return clean(glossary.load_series(series).get("style"))


def put(series: str, changes: dict) -> tuple[dict, dict]:
    """Save the series' style; returns (old, new). Nothing is re-dubbed here (the app offers it)."""
    check(changes)
    g = glossary.load_series(series)
    old = clean(g.get("style"))
    new = {**old, **changes}
    if new == DEFAULT:
        g.pop("style", None)
    else:
        g["style"] = new
    glossary.save_series(series, g)
    return old, new


def is_default(style: dict | None) -> bool:
    return clean(style) == DEFAULT


def rules(style: dict | None) -> str:
    """Extra prompt rules for a non-default style ('' for the default)."""
    s = clean(style)
    if s == DEFAULT:
        return ""
    out = ["Translation style for this series (the user's choice; it wins over the rules above):"]
    if s["honorifics"] == "keep":
        out.append("- KEEP Japanese honorifics exactly as in the subtitle (Ippo-san, Takamura-senpai, Kamogawa-sensei).")
    out.append("- Register: " + ("casual, everyday spoken English (contractions, natural slang)." if s["register"] == "casual"
                                 else "formal, polite English (fewer contractions, no slang)."))
    out.append("- Language: " + ("keep swearing mild (damn, hell; no strong profanity)." if s["language"] == "mild"
                                 else "strong language is fine where the character's tone calls for it."))
    return "\n".join(out) + "\n"


def system_prompt(base: str, style: dict | None) -> str:
    s = clean(style)
    if s == DEFAULT:
        return base
    if s["honorifics"] == "keep":
        base = base.replace("Drop Japanese honorifics (-kun, -san, -senpai...) unless "
                            "they carry real meaning in context.", "Keep Japanese honorifics as written.")
        base = base.replace("(you may only drop honorifics and fix something unspeakable)",
                            "(you may only fix something unspeakable)")
    return base + "\n" + rules(s)


def affected(lines: list[dict], old: dict, new: dict) -> list[int]:
    """Lines whose dub text a style change can change: an honorifics change touches lines with an honorific in the
    subtitle; a register or language change touches every spoken line."""
    old, new = clean(old), clean(new)
    spoken = [ln for ln in lines if not ln.get("skip")]
    if old["register"] != new["register"] or old["language"] != new["language"]:
        return [ln["id"] for ln in spoken]
    if old["honorifics"] != new["honorifics"]:
        return [ln["id"] for ln in spoken if HONORIFIC.search(ln.get("sub_text") or "")]
    return []

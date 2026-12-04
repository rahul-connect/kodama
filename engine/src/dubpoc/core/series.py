"""Series (M6, docs/API.md "Series"): one show across its seasons. Name pronunciations live in
glossary/<series>.json (glossary.series_for / use_series / aliases); the voice library in core/voicelib.py."""

from __future__ import annotations

from pathlib import Path

from pydantic import BaseModel, Field

from .. import glossary, llm
from . import voicelib

ASK = llm.ask  # tests replace it (no network)
_GUESSES: dict[str, tuple[str, bool]] = {}  # file series name -> (series, known): one LLM request per name


class SeriesNotFound(KeyError):
    pass


def sid(name: str) -> str:
    return f"s_{glossary.slug(name)}"


def names() -> list[str]:
    """Every series: those with a glossary file or a voice library."""
    out = {s["name"] for s in glossary.known_series()}
    out |= {lib["series"] for lib in voicelib.all_series()}
    return sorted(out, key=str.lower)


def by_id(series_id: str) -> str:
    for n in names():
        if sid(n) == series_id:
            return n
    raise SeriesNotFound(series_id)


def item(name: str) -> dict:
    g = glossary.load_series(name)
    lib = voicelib.load(name)
    has = voicelib.exists(name)
    return {"id": sid(name), "name": name, "aliases": g.get("aliases") or [], "names": len(g.get("names") or {}),
            "characters": len(lib["characters"]) if has else 0, "size_bytes": voicelib.size_bytes(name),
            "last_used": lib.get("last_used") if has else None, "keep": bool(lib.get("keep")) if has else False,
            "expires_at": voicelib.expires_at(lib) if has else None}


def listing() -> list[dict]:
    return [item(n) for n in names()]


class _Guess(BaseModel):
    series: str = Field(description="The series' name: one of the known series if the file belongs to it, "
                                    "else the show's own name, without season, episode or release words.")
    known: bool = Field(description="true if it is one of the known series (another season, part or title of it)")


GUESS_SYSTEM = ("You match a video file to the anime series it belongs to. Seasons, sequels and sub-titles of one show "
                "(e.g. 'Hajime no Ippo', 'Hajime no Ippo New Challenger', 'Hajime no Ippo Rising') are ONE series. "
                "Answer with the known series' exact name when the file belongs to it.")


def guess(file: str) -> dict:
    """Which series a video belongs to: file name first (known name, alias, or a known name it starts with),
    then the LLM (cached per name); a new series named after the file when nothing matches or no LLM answers."""
    stem = Path(file).stem
    raw = glossary.series_name(stem)
    known = names()
    hit = glossary.series_for(stem)
    if hit in known:
        name, source = hit, "known"
    elif not known:
        name, source = raw, "file name"
    else:
        if raw not in _GUESSES:
            def render(_items: list) -> str:
                return (f"Known series: {', '.join(known)}\nFile name: {Path(file).name}\n"
                        f"Series name from the file name: {raw}")
            try:
                out, _ = ASK("series guess", [raw], render, _Guess, list_field="series", system=GUESS_SYSTEM)
                g = " ".join((out.series or "").split())[:80]
                if g:
                    _GUESSES[raw] = (glossary.find_series(g) or g, bool(out.known))
            except Exception:  # noqa: BLE001 - no LLM: the file name decides
                pass
        name, source = (_GUESSES[raw][0], "language model") if raw in _GUESSES else (raw, "file name")
    return {"series": {"id": sid(name), "name": name}, "source": source, "new": name not in known, "from_file": raw,
            "known": [{"id": sid(n), "name": n} for n in known]}


def keep(series_id: str, value: bool) -> dict:
    name = by_id(series_id)
    voicelib.set_keep(name, value)
    return item(name)


def delete(series_id: str) -> int:
    return voicelib.delete(by_id(series_id))


def series_names(series_id: str) -> dict:
    """GET /v1/series/{id}/names: every name of the series and how it is said."""
    name = by_id(series_id)
    g = glossary.load_series(name)
    return {"series": {"id": series_id, "name": name},
            "names": [{"name": n, "say": e.get("tts") or n, "set_by": "you" if e.get("status") == "user" else "auto"}
                      for n, e in sorted(g["names"].items())]}


def set_series_names(series_id: str, changes: list) -> dict:
    from .review import apply_name_changes  # noqa: PLC0415

    name = by_id(series_id)
    g = glossary.load_series(name)
    apply_name_changes(g, changes, set(g["names"]))
    glossary.save_series(name, g)
    return series_names(series_id)

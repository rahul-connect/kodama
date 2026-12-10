"""M7e: lines whose dub script was written by a lower-grade model (`script_by` in the clip's job/lines.json, set by
adapt.py), and the "Improve <n> lines with <model>" offer once a better model can answer again. The improvement is a
re-dub of only those lines: prepare runs with --redo-weak (the lower-grade batches are written again by the best
model, the user's own fixes still win), and the GPU regenerates only the lines whose text changed."""
from __future__ import annotations

import json

from .. import llm, llm_providers as lp
from . import service


def _prepared(j) -> list[dict]:
    p = service.clip_dir(j) / "job" / "lines.json"
    try:
        d = json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        return []
    return d.get("lines") or [] if d.get("clip_id") in (None, j.clip_id) else []


def grades(j) -> dict[int, str]:
    """{line id: grade} of every prepared line with a known writer."""
    return {ln["id"]: g for ln in _prepared(j) if (g := lp.grade_of_label(ln.get("script_by")))}


def best_available() -> tuple[str, str] | None:
    """(label, grade) of the best model that can answer right now (in the user's order)."""
    best = None
    for kind, model in llm.chain():
        g = lp.grade(kind, model)[0]
        if best is None or lp.rank(g) > lp.rank(best[1]):
            best = (llm.label(kind, model), g)
    return best


def lower_lines(j, rows: list[dict] | None = None) -> list[int]:
    """Lines written by a model below the best one set up; not skipped, not rewritten by the user."""
    top = lp.rank(llm.best_grade())
    own = {r["id"] for r in rows or [] if r.get("pending") or r.get("skip")}
    return [i for i, g in grades(j).items() if lp.rank(g) < top and i not in own]


def offer(j, rows: list[dict] | None = None) -> dict | None:
    """{"count", "line_ids", "model", "grade"} when a better model than the one that wrote them answers now."""
    ids = lower_lines(j, rows)
    best = best_available()
    if not ids or not best:
        return None
    g = grades(j)
    ids = [i for i in ids if lp.rank(g[i]) < lp.rank(best[1])]
    if not ids:
        return None
    return {"count": len(ids), "line_ids": ids, "model": best[0], "grade": best[1]}

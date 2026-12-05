"""Answer a keyless GPU's rewrite requests on the Mac (Kaggle cannot receive API keys).

The worker lists lines that still don't fit after stretching as report["rewrite_requests"]
(same items it would send to the LLM itself). Here the Mac asks the same LLM chain once and
returns candidates for job/rewrite_candidates.json; a second GPU run regenerates only those
lines and keeps a rewrite only if it fits better (the worker's own rule). Keys stay on the Mac.
"""

from __future__ import annotations

import json
import sys

from pydantic import BaseModel

from .paths import COLAB_DIR


class _Rewrite(BaseModel):
    id: int
    dub_text: str


class _Rewrites(BaseModel):
    lines: list[_Rewrite]


def answer(report: dict, log=print) -> list[dict]:
    reqs = report.get("rewrite_requests") or []
    if not reqs:
        return []
    if str(COLAB_DIR) not in sys.path:
        sys.path.insert(0, str(COLAB_DIR))
    import gemini_rest as gr  # noqa: PLC0415

    from . import llm  # noqa: PLC0415  (the user's providers, in the user's order; metered there)

    try:
        got, model = llm.ask("rewrite (Mac, for a GPU without keys)", reqs,
                             lambda part: json.dumps(part, ensure_ascii=False), _Rewrites, system=gr.PROMPT,
                             temperature=0.2, out_per_item=60)
        new = {int(r.id): r.dub_text.strip() for r in got.lines}
    except RuntimeError as e:
        log(f"  rewrite: {str(e)[:120]}")
        new, model = {}, None
    out = []
    for r in reqs:
        t = new.get(r["id"], "")
        if t and t != r["current"] and r["min_words"] <= gr.word_count(t) <= r["max_words"]:
            out.append({"id": r["id"], "from": r["current"], "to": t, "model": model})
    log(f"  {len(out)} of {len(reqs)} line(s) got a usable rewrite" + (f" from {model}" if model else " (no LLM answered)"))
    return out

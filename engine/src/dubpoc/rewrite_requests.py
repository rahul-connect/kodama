"""Answer a keyless GPU's rewrite requests on the Mac (Kaggle cannot receive API keys).

The worker lists lines that still don't fit after stretching as report["rewrite_requests"]
(same items it would send to the LLM itself). Here the Mac asks the same LLM chain once and
returns candidates for job/rewrite_candidates.json; a second GPU run regenerates only those
lines and keeps a rewrite only if it fits better (the worker's own rule). Keys stay on the Mac.
"""

from __future__ import annotations

import sys

from .core.usage import record_llm
from .paths import COLAB_DIR
from .providers.remote import env_value


def answer(report: dict, log=print) -> list[dict]:
    reqs = report.get("rewrite_requests") or []
    if not reqs:
        return []
    if str(COLAB_DIR) not in sys.path:
        sys.path.insert(0, str(COLAB_DIR))
    import gemini_rest as gr  # noqa: PLC0415

    gr.GROQ_KEY = env_value("GROQ_API_KEY")
    new, model = gr.rewrite(reqs, env_value("GEMINI_API_KEY"), lambda m: log(f"  rewrite: {m}"))
    record_llm(model or "gemini", 1, ok=bool(model), step="rewrite (Mac, for a GPU without keys)")
    out = []
    for r in reqs:
        t = new.get(r["id"], "")
        if t and t != r["current"] and r["min_words"] <= gr.word_count(t) <= r["max_words"]:
            out.append({"id": r["id"], "from": r["current"], "to": t, "model": model})
    log(f"  {len(out)} of {len(reqs)} line(s) got a usable rewrite" + (f" from {model}" if model else " (no LLM answered)"))
    return out

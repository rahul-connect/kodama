"""Run an engine command with a deterministic, offline stand-in for the LLM.

    python fake_llm_run.py prepare --full --video clip.mkv

Replaces dubpoc.llm.ask (the one entry point every LLM step goes through) with answers
built from the request itself: the dub script repeats the subtitle, short interjections are
skipped, names come from a fixed list, and speakers alternate between two characters.
"""

from __future__ import annotations

import importlib
import re
import sys

NAMES = ("Ippo", "Takamura")
INTERJECTIONS = {"huh", "eh", "ehh", "ah", "oh"}


def fake_ask(step, items, render, schema, list_field="lines", **_):
    kind = schema.__name__
    if kind == "DubScript":  # dub script and word-range fixes
        out = []
        for it in items:
            text = it.get("text") or it.get("subtitle") or ""
            skip = re.sub(r"[^a-z]", "", text.lower()) in INTERJECTIONS
            out.append({"id": it["id"], "dub_text": "" if skip else text, "skip": skip, "emotion_hint": "calm"})
    elif kind == "NameList":
        text = "\n".join(items)
        out = [{"name": n, "kind": "person"} for n in NAMES if re.search(rf"\b{n}\b", text)]
    elif kind == "Guesses":
        out = [{"id": it["id"], "character": NAMES[it["id"] % 2], "confidence": "high"} for it in items]
    else:
        raise RuntimeError(f"fake LLM: no answer for {kind} ({step})")
    from dubpoc import llm  # noqa: PLC0415

    llm.LOG.append({"step": step, "provider": "fake/test-llm", "requests": 1})
    return schema.model_validate({list_field: out}), "fake/test-llm"


def main() -> None:
    cmd, args = sys.argv[1], sys.argv[2:]
    from dubpoc import llm  # noqa: PLC0415

    llm.ask = fake_ask
    sys.argv = [cmd, *args]
    importlib.import_module(f"dubpoc.{cmd}").main()


if __name__ == "__main__":
    main()

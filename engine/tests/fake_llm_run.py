"""Run an engine command with a deterministic, offline stand-in for the LLM.

    python fake_llm_run.py prepare --full --video clip.mkv

Replaces kodama_engine.llm.ask (the one entry point every LLM step goes through) with answers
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
    import os  # noqa: PLC0415

    if kind == "DubScript" and os.environ.get("FAKE_LLM_SCRIPT_DOWN"):  # the best model is busy (applying fixes test)
        raise RuntimeError(f"fake LLM: {step}: the best language model is not available")
    if kind == "DubScript":  # dub script and word-range fixes
        out = []
        for it in items:
            text = it.get("text") or it.get("subtitle") or ""
            skip = re.sub(r"[^a-z]", "", text.lower()) in INTERJECTIONS
            out.append({"id": it["id"], "dub_text": "" if skip else text, "skip": skip, "emotion_hint": "calm"})
    elif kind == "NameList":
        text = "\n".join(items)
        out = [{"name": n, "kind": "person"} for n in NAMES if re.search(rf"\b{n}\b", text)]
    elif kind == "_Lines":  # M6b translation: a recognisable English stand-in, one per line
        out = [{"id": it["id"], "english": f"EN {it['id']}: {it['text']}"} for it in items]
    elif kind == "Guesses":
        out = [{"id": it["id"], "character": NAMES[it["id"] % 2], "confidence": "high"} for it in items]
    else:
        raise RuntimeError(f"fake LLM: no answer for {kind} ({step})")
    from kodama_engine import llm  # noqa: PLC0415

    llm.LOG.append({"step": step, "provider": "fake/test-llm", "requests": 1})
    return schema.model_validate({list_field: out}), "fake/test-llm"


def fake_source() -> None:
    """M6b without models: the spoken language comes from $FAKE_SPOKEN (else the track's tag counts), and
    "transcription" gives one Japanese segment per speech chunk."""
    import os  # noqa: PLC0415

    from kodama_engine import source  # noqa: PLC0415

    source.DETECT = lambda x: os.environ.get("FAKE_SPOKEN") or None
    source.speech_chunks = lambda x, **_: [(a, min(a + 2.5, len(x) / 16000)) for a in range(0, int(len(x) / 16000) - 1, 3)]
    source.TRANSCRIBE = lambda x, lang: [{"start": 0.0, "end": len(x) / 16000, "text": "こんにちは、テストです"}]


def main() -> None:
    cmd, args = sys.argv[1], sys.argv[2:]
    from kodama_engine import llm  # noqa: PLC0415

    llm.ask = fake_ask
    fake_source()
    sys.argv = [cmd, *args]
    importlib.import_module(f"kodama_engine.{cmd}").main()


if __name__ == "__main__":
    main()

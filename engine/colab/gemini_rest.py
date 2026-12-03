"""LLM client for the Colab rewrite loop (stdlib only). Same fallback order as on the Mac:
Gemini best -> Gemini second -> Groq (if GROQ_API_KEY) -> Gemini flash-lite. Keys arrive
through the environment (Colab Secrets) and are only ever sent in request headers."""

from __future__ import annotations

import json
import re
import time
import urllib.error
import urllib.request

MODELS = ("gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.5-flash", "gemini-3.5-flash-lite")
GROQ = "groq"
GROQ_KEY: str | None = None  # set by the worker from the environment
GROQ_SCHEMA = {"type": "object", "properties": {"lines": {"type": "array", "items": {
    "type": "object", "properties": {"id": {"type": "integer"}, "dub_text": {"type": "string"}}}}}}


def chain() -> list[str]:
    """Gemini best, Gemini second, Groq (or Gemini 3.5 flash without a Groq key), flash-lite."""
    return [MODELS[0], MODELS[1], GROQ if GROQ_KEY else MODELS[2], MODELS[3]]
URL = "https://generativelanguage.googleapis.com/v1beta/models/{}:generateContent"

PROMPT = """\
You rewrite English anime dub lines that do not fit how long the Japanese actor speaks.
For every input line return a dub_text with between min_words and max_words words
(a hyphenated stammer like "I-I" is one word), close to ideal_words.
- Prefer the original subtitle wording: use it verbatim, or change as little of it as
  possible to fit. Do not paraphrase when the subtitle fits.
- Keep the meaning, the character names and any stammer. No new plot information.
- previous and next are context only.
"""
SCHEMA = {"type": "OBJECT", "required": ["lines"], "properties": {"lines": {"type": "ARRAY", "items": {
    "type": "OBJECT", "required": ["id", "dub_text"],
    "properties": {"id": {"type": "INTEGER"}, "dub_text": {"type": "STRING"}}}}}}


def word_count(text: str) -> int:
    return len(re.findall(r"[\w'’-]+", text))


BUDGET_S = 100.0  # longest time one call may hold up the dub, all retries included
_out: set[str] = set()  # models that are out of quota (429) or unusable: not asked again this session


def available() -> bool:
    return any(m not in _out for m in chain())


def _groq(items: list[dict], end: float, log) -> dict[int, str]:
    import groq_rest  # noqa: PLC0415

    try:
        d = groq_rest.chat_json(PROMPT, json.dumps(items, ensure_ascii=False), GROQ_SCHEMA, GROQ_KEY, name="rewrites",
                                temperature=0.2, max_tokens=600 + 60 * len(items), log=log, deadline=end)
    except groq_rest.TooLarge:
        if len(items) < 2:
            raise
        h = len(items) // 2  # split until each request fits the free plan's per-minute budget
        return {**_groq(items[:h], end, log), **_groq(items[h:], end, log)}
    return {int(l["id"]): str(l["dub_text"]).strip() for l in d["lines"]}


def rewrite(items: list[dict], key: str | None, log=print) -> tuple[dict[int, str], str | None]:
    """({id: new text}, provider). ({}, None) when every provider is overloaded, out of quota,
    unreachable or answers nonsense: the caller simply keeps the lines as they are. Never raises."""
    body = json.dumps({
        "systemInstruction": {"parts": [{"text": PROMPT}]},
        "contents": [{"role": "user", "parts": [{"text": json.dumps(items, ensure_ascii=False)}]}],
        "generationConfig": {"temperature": 0.2, "responseMimeType": "application/json", "responseSchema": SCHEMA},
    }).encode()
    end = time.time() + BUDGET_S
    for rnd in range(2):
        for model in [m for m in chain() if m not in _out]:
            left = end - time.time()
            if left < 3:
                log("the LLMs are too slow; skipping the rewrites of this chunk")
                return {}, None
            if model == GROQ:
                try:
                    return _groq(items, end, log), "groq/openai/gpt-oss-120b"
                except Exception as e:  # noqa: BLE001 - never print the request
                    log(f"groq: {type(e).__name__}: {str(e)[:100]}")
                    if "quota exhausted" in str(e) or "HTTP 401" in str(e):
                        _out.add(GROQ)
                    continue
            if not key:
                continue
            req = urllib.request.Request(URL.format(model), data=body, method="POST",
                                         headers={"Content-Type": "application/json", "x-goog-api-key": key})
            try:
                with urllib.request.urlopen(req, timeout=min(45, left)) as r:
                    d = json.load(r)
                text = "".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"])
                out = {int(l["id"]): str(l["dub_text"]).strip() for l in json.loads(text)["lines"]}
                return out, model
            except urllib.error.HTTPError as e:
                log(f"{model}: HTTP {e.code}")
                if e.code in (400, 401, 403):  # bad key or request: no other Gemini model will differ
                    _out.update(MODELS)
                elif e.code in (404, 429):
                    _out.add(model)
            except Exception as e:  # noqa: BLE001 - network / parse errors; never print the request
                log(f"{model}: {type(e).__name__}")
        if not available():
            log("no LLM is available any more; the rest of this run goes on without rewrites")
            return {}, None
        if rnd == 0 and end - time.time() > 15:
            time.sleep(10)
    return {}, None

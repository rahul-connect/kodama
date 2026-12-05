"""One way to ask an LLM for structured JSON, with the same fallback order everywhere.

M7d: the order is the user's (llm_providers.settings(): Settings → Language models); each provider that is set
up joins the chain in that order. Gemini expands to best -> second, and its flash-lite model goes last. Default
(nothing chosen): Gemini best -> Gemini second -> Groq -> OpenRouter -> OpenAI -> Anthropic -> own server ->
Gemini flash-lite, each only when it has a key (own server: an address + model).

Gemini gets the whole request. Groq's free plan allows ~8,000 tokens a minute, so for Groq
the items are split into requests that fit (each answer is a list, the parts are joined),
and the client waits for the per-minute budget. Every step's provider goes into LOG.
A flash-lite answer counts as weak (provisional); Groq and the larger Gemini models do not.
"""

from __future__ import annotations

import os
import re
import sys
import time
from typing import Any, Callable

from google.genai import types
from pydantic import BaseModel

from .paths import COLAB_DIR, DATA_ROOT
from .adapt import EXHAUSTED, FALLBACK_MODELS, _client, model_name

sys.path.insert(0, str(COLAB_DIR))
import groq_rest  # noqa: E402  (shared with the Colab worker)
from . import llm_providers as lp  # noqa: E402

LITE = "gemini-3.5-flash-lite"
LOG: list[dict] = []  # {"step", "provider", "requests"}
OUT: set[str] = set()  # M7d providers out of quota in this run
GROQ_OUT: set[str] = set()  # "quota" once the daily quota is gone: not asked again this run
_GEMINI: list = []  # one client for the whole run (a temporary one is closed before its request is sent)
GEMINI_FAIL: dict[str, str] = {}  # Gemini model -> why its last request failed, in plain words (shown in warnings)


def why_failed(e: Exception) -> str:
    """A provider error in plain words."""
    code, s = getattr(e, "code", None), str(e)
    if code == 429 or "RESOURCE_EXHAUSTED" in s:
        return "over its quota (429 RESOURCE_EXHAUSTED)"
    if code == 503 or "UNAVAILABLE" in s:
        return "overloaded at Google (503 UNAVAILABLE)"
    if code == 504 or "DEADLINE_EXCEEDED" in s:
        return "too slow to answer (504 DEADLINE_EXCEEDED)"
    if code in (401, 403) or "API key" in s or "PERMISSION_DENIED" in s:
        return "the key was refused"
    return f"{type(e).__name__}: {s[:80]}"


def gemini_reason() -> str | None:
    """Why Gemini did not answer in this run (None: it did, or was never asked)."""
    if not os.environ.get("GEMINI_API_KEY"):
        from dotenv import load_dotenv  # noqa: PLC0415

        load_dotenv(DATA_ROOT / ".env")
        if not os.environ.get("GEMINI_API_KEY"):
            return "there is no Gemini key"
    if not GEMINI_FAIL:
        return None
    by: dict[str, list[str]] = {}
    for m, r in GEMINI_FAIL.items():
        by.setdefault(r, []).append(m)
    return "; ".join(f"{', '.join(ms)} {r}" for r, ms in by.items())


def gemini():
    if not _GEMINI:
        _GEMINI.append(_client())
    return _GEMINI[0]


def groq_key() -> str | None:
    from dotenv import load_dotenv  # noqa: PLC0415

    load_dotenv(DATA_ROOT / ".env")
    return os.environ.get("GROQ_API_KEY") or None


def gemini_key() -> str | None:
    if not os.environ.get("GEMINI_API_KEY"):
        from dotenv import load_dotenv  # noqa: PLC0415

        load_dotenv(DATA_ROOT / ".env")
    return os.environ.get("GEMINI_API_KEY") or None


def chain() -> list[tuple[str, str]]:
    """[(kind, model)] in fallback order: the user's order, only providers that are set up and not out of quota."""
    s = lp.settings()
    out: list[tuple[str, str]] = []
    gem = False
    for kind in s["order"]:
        if kind == "gemini":
            if not gemini_key():
                continue
            best = model_name()
            second = next(m for m in FALLBACK_MODELS if m != best and "lite" not in m)
            out += [("gemini", best), ("gemini", second)]
            gem = True
        elif kind == "groq":
            if groq_key() and "quota" not in GROQ_OUT and not lp.out_until("groq"):
                out.append(("groq", groq_rest.MODEL))
        elif lp.configured(kind, s) and kind not in OUT and not lp.out_until(kind):
            out.append((kind, lp.model_for(kind, s) or ""))
    if gem:
        out.append(("gemini", LITE))
    return out


def label(kind: str, model: str) -> str:
    return model if kind == "gemini" else f"{kind}/{model}"


def is_weak(provider: str) -> bool:
    return "lite" in provider


def _groq_parts(items: list, render: Callable[[list], str], system: str | None, out_per_item: int) -> list[list]:
    """Split items so that each request (prompt + expected answer) fits Groq's budget."""
    parts, cur = [], []
    for it in items:
        trial = cur + [it]
        need = groq_rest.est_tokens((system or "") + render(trial)) + _max_tokens(len(trial), out_per_item)
        if cur and need > groq_rest.REQUEST_MAX * 0.8:
            parts.append(cur)
            cur = [it]
        else:
            cur = trial
    return parts + ([cur] if cur else [])


def _max_tokens(n: int, out_per_item: int) -> int:
    return 600 + n * out_per_item  # answer + room for the (low) reasoning


def ask(step: str, items: list, render: Callable[[list], str], schema: type[BaseModel], list_field: str = "lines",
        system: str | None = None, temperature: float = 0.0, rounds: int = 1, out_per_item: int = 60,
        thinking: bool = False, skip: Callable[[str], bool] | None = None) -> tuple[BaseModel, str]:
    """Answer for all items, parsed as `schema`, and the provider that gave it.
    `skip(provider)` can rule a provider out (e.g. a weak one when a strong answer is cached).
    Raises RuntimeError when every provider failed in every round."""
    last: Exception | None = None
    if not chain():
        raise RuntimeError(f"{step}: no language model is set up (LLM_NONE)")
    for rnd in range(rounds):
        for kind, model in chain():
            name = label(kind, model)
            if (kind == "gemini" and model in EXHAUSTED) or (skip and skip(name)):
                continue
            try:
                if kind == "gemini":
                    cfg = dict(temperature=temperature, response_mime_type="application/json", response_schema=schema)
                    if system:
                        cfg["system_instruction"] = system
                    if thinking:
                        cfg["thinking_config"] = types.ThinkingConfig(thinking_budget=-1)
                    r = gemini().models.generate_content(model=model, contents=render(items),
                                                          config=types.GenerateContentConfig(**cfg))
                    out = r.parsed if isinstance(r.parsed, schema) else schema.model_validate_json(r.text or "")
                    n = 1
                elif kind != "groq":
                    js = schema.model_json_schema()
                    mt = _max_tokens(len(items), out_per_item) + (2000 if kind == "openai" else 0)
                    if kind == "anthropic":
                        d = lp.anthropic_json(system, render(items), js, schema.__name__, temperature, mt,
                                              log=lambda m: print("  " + m))
                    else:
                        d = lp.openai_json(kind, system, render(items), js, schema.__name__, temperature, mt,
                                           log=lambda m: print("  " + m))
                    out, n = schema.model_validate(d), 1
                else:
                    parts = _groq_parts(items, render, system, out_per_item)
                    got: list[Any] = []
                    for k, part in enumerate(parts, 1):
                        if len(parts) > 1:
                            print(f"  {step}: Groq request {k}/{len(parts)} ({len(part)} items)")
                        d = groq_rest.chat_json(system, render(part), schema.model_json_schema(), groq_key(),
                                                name=schema.__name__, temperature=temperature,
                                                max_tokens=_max_tokens(len(part), out_per_item),
                                                log=lambda m: print("  " + m))
                        got += d.get(list_field, [])
                    out, n = schema.model_validate({list_field: got}), len(parts)
                if kind == "gemini":
                    GEMINI_FAIL.pop(model, None)
                LOG.append({"step": step, "provider": name, "requests": n})
                _meter(name, n, True, step)
                print(f"  {step}: answered by {name}" + (f" ({n} requests)" if n > 1 else ""))
                return out, name
            except Exception as e:  # noqa: BLE001 - overloaded, quota, timeout, bad JSON: next provider
                last = e
                if kind == "gemini":
                    GEMINI_FAIL[model] = why_failed(e)
                    if getattr(e, "code", None) == 429:
                        EXHAUSTED.add(model)
                if kind == "groq" and "quota exhausted" in str(e):
                    GROQ_OUT.add("quota")
                    m = re.search(r"for (\d+) min", str(e))
                    lp.mark_out("groq", 60 * float(m[1]) if m else 3600, "quota")
                if isinstance(e, lp.QuotaOut):
                    OUT.add(kind)
                print(f"  {step}: {name}: {type(e).__name__}: {str(e)[:110]}")
                _meter(name, 1, False, step)  # a failed request still uses quota
        if rnd + 1 < rounds:
            wait = 20 * (rnd + 1)
            print(f"  {step}: every provider failed; retrying in {wait}s...")
            time.sleep(wait)
    LOG.append({"step": step, "provider": "failed", "requests": 0})
    raise RuntimeError(f"{step}: no provider answered ({type(last).__name__ if last else '-'}: {str(last)[:120]})")


def _meter(provider: str, n: int, ok: bool, step: str) -> None:
    from .core.usage import record_llm  # noqa: PLC0415

    record_llm(provider, n, ok, step)


def summary() -> list[str]:
    by: dict[str, dict[str, int]] = {}
    for e in LOG:
        by.setdefault(e["step"], {})
        by[e["step"]][e["provider"]] = by[e["step"]].get(e["provider"], 0) + 1
    return [f"{step}: " + ", ".join(f"{p} x{n}" for p, n in ps.items()) for step, ps in by.items()]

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

import json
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


def gemini_out(model: str) -> bool:
    """A Gemini model answered 429 (its free daily quota is used up): skipped by every job until Google's reset
    (midnight Pacific). Kept in <app-data>/llm_quota.json, so a new job does not spend a failed request on it."""
    return model in EXHAUSTED or bool(lp.out_until(f"gemini:{model}"))


def mark_gemini_out(model: str) -> None:
    from .core import quota  # noqa: PLC0415

    EXHAUSTED.add(model)
    lp.mark_out(f"gemini:{model}", quota.next_reset("day", kind="gemini") - time.time(), "quota")


def out_models() -> list[str]:
    """Gemini models out of quota now (the GPU worker skips them too: job lines.json `llm_out`)."""
    return sorted({m for m in (model_name(), *FALLBACK_MODELS, LITE) if gemini_out(m)})


def is_quota(e: Exception) -> bool:
    s = str(e)
    return (getattr(e, "code", None) == 429 or "RESOURCE_EXHAUSTED" in s or "quota exhausted" in s
            or isinstance(e, lp.QuotaOut))


def chain(light: bool = False) -> list[tuple[str, str]]:
    """[(kind, model)] in fallback order: the user's order, only providers that are set up and not out of quota.
    `light`: a simple step (e.g. the name list) asks Gemini's flash-lite first, which has its own, larger free quota,
    so the main models' daily requests are kept for the dub script and the speakers."""
    s = lp.settings()
    out: list[tuple[str, str]] = []
    gem = False
    for kind in s["order"]:
        if kind == "gemini":
            if not gemini_key():
                continue
            best = model_name()
            second = next(m for m in FALLBACK_MODELS if m != best and "lite" not in m)
            out += [("gemini", m) for m in (best, second) if not gemini_out(m)]
            gem = True
        elif kind == "groq":
            if groq_key() and "quota" not in GROQ_OUT and not lp.out_until("groq"):
                out.append(("groq", groq_rest.MODEL))
        elif lp.configured(kind, s) and kind not in OUT and not lp.out_until(kind):
            out.append((kind, lp.model_for(kind, s) or ""))
    if gem and not gemini_out(LITE):
        if light:
            out.insert(0, ("gemini", LITE))
        else:
            out.append(("gemini", LITE))
    if (first := os.environ.get("DUBPOC_LLM_FIRST")) and any(k == first for k, _ in out):
        out = [x for x in out if x[0] == first] + [x for x in out if x[0] != first]  # M7e: the user's pick
    return out


# ---------------------------------------------------------------------- M7e: quality steps and the fallback rule
# Steps whose result the viewer hears (the dub script, translated subtitles): they use a lower-grade model only
# when the user allows it ("When the best model isn't available": ask / wait / continue, or a provider they picked
# for this job). Every other step (speaker naming, the name list, checks) takes any model in the user's order.
# Ask Kodama is not one: it only proposes changes the user reads before anything runs, so it takes the whole chain.
QUALITY_STEPS = {"dub script", "word-range fixes", "translate subtitles", "rewrite (Mac, for a GPU without keys)",
                 "improve lines"}


class AllFailed(RuntimeError):
    """Every set-up model failed: `reasons` says why for each provider, in plain words ("Google Gemini's free daily
    limit is used up", "Groq isn't answering right now")."""

    def __init__(self, msg: str, reasons: list[str]):
        super().__init__(msg)
        self.reasons = reasons


def failure_reasons(failed: dict | None = None) -> list[str]:
    """Why each set-up provider cannot answer now (one line per provider, in the user's order)."""
    out, seen = [], set()
    for kind, model in configured_models():
        if kind in seen:
            continue
        tried = [(k, m) for (k, m) in (failed or {}) if k == kind]
        out.append(why_out([tried[0] if tried else (kind, model)], failed)[1])
        seen.add(kind)
    return out


class BestUnavailable(RuntimeError):
    """The best configured model cannot answer a quality step and the user has not allowed a lower one: `info` says
    what is out, the next model and its grade, the other configured providers and when the best one is back."""

    def __init__(self, info: dict):
        super().__init__(f"{info['step']}: the best language model is not available (LLM_CHOICE)")
        self.info = info


def configured_models() -> list[tuple[str, str]]:
    """Every set-up provider's models in the user's order, out of quota or not."""
    s = lp.settings()
    out: list[tuple[str, str]] = []
    for kind in s["order"]:
        if kind == "gemini" and gemini_key():
            best = model_name()
            second = next(m for m in FALLBACK_MODELS if m != best and "lite" not in m)
            out += [("gemini", best), ("gemini", second), ("gemini", LITE)]
        elif kind == "groq" and groq_key():
            out.append(("groq", groq_rest.MODEL))
        elif kind not in ("gemini", "groq") and lp.configured(kind, s):
            out.append((kind, lp.model_for(kind, s) or ""))
    return out


def best_grade() -> str | None:
    gs = [lp.grade(k, m)[0] for k, m in configured_models()]
    return max(gs, key=lp.rank) if gs else None


def policy() -> str:
    """This job's choice (DUBPOC_LLM_POLICY, set by the runner from the job) or the setting."""
    p = os.environ.get("DUBPOC_LLM_POLICY")
    return p if p in lp.FALLBACKS else lp.settings()["fallback"]


def _best_back_at(best: list[tuple[str, str]]) -> float:
    """When the first best-grade provider can answer again: its quota reset, else in 15 minutes (overloaded)."""
    from .core import quota  # noqa: PLC0415

    now = time.time()
    times = []
    for kind, model in best:
        if kind == "gemini" and gemini_out(model):
            times.append(quota.next_reset("day", now, "gemini"))
        elif kind != "gemini" and (u := lp.out_until(kind)):
            times.append(u)
    return min(times) if times else now + 15 * 60


def why_out(best: list[tuple[str, str]], failed: dict | None = None) -> tuple[str, str]:
    """The real reason the best model cannot answer, as (code, words): `daily_limit` ("Google Gemini's free daily
    limit is used up"), `minute_limit` ("… per-minute limit is reached"), `down` ("… isn't answering right now")."""
    failed = failed or {}
    now = time.time()
    kind, model = best[0] if best else ("gemini", model_name())
    name = lp.KINDS.get(kind, {}).get("label", kind)
    until = lp.out_until(f"gemini:{model}" if kind == "gemini" else kind)
    e = failed.get((kind, model))
    if e is not None and (getattr(e, "code", None) in (401, 403) or "API key" in str(e) or "PERMISSION_DENIED" in str(e)):
        return "key", f"{name} refused the key"
    if (kind == "gemini" and model in EXHAUSTED) or (until and until - now > 3600):
        return "daily_limit", f"{name}'s free daily limit is used up"
    if until or (e is not None and is_quota(e)):
        return "minute_limit", f"{name}'s per-minute limit is reached"
    return "down", f"{name} isn't answering right now"


def choice_info(step: str, lower: list[tuple[str, str]], top: str, failed: dict | None = None) -> dict:
    cfg = configured_models()
    best = [(k, m) for k, m in cfg if lp.grade(k, m)[0] == top]
    avail = chain()
    nk, nm = lower[0]
    others, seen = [], {nk}
    for k, m in avail:
        if k not in seen and (k, m) not in best:
            seen.add(k)
            others.append({"provider": k, "label": label(k, m), "grade": lp.grade(k, m)[0]})
    reason, words = why_out(best, failed)
    return {"step": step, "best": label(*best[0]) if best else None, "best_grade": top,
            "reason": reason, "reason_text": words,
            "next": {"provider": nk, "label": label(nk, nm), "grade": lp.grade(nk, nm)[0]},
            "others": others, "reset_at": round(_best_back_at(best)), "policy": policy()}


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
        thinking: bool = False, skip: Callable[[str], bool] | None = None,
        light: bool = False, allow_lower: bool = False) -> tuple[BaseModel, str]:
    """Answer for all items, parsed as `schema`, and the provider that gave it.
    `skip(provider)` can rule a provider out (e.g. a weak one when a strong answer is cached).
    `light`: a simple step; Gemini flash-lite is asked first (see chain).
    Raises RuntimeError when every provider failed in every round. A round in which every provider was out of quota
    is not repeated (a retry would only spend more failed requests)."""
    last: Exception | None = None
    if not chain():
        raise RuntimeError(f"{step}: no language model is set up (LLM_NONE)")
    guard = step in QUALITY_STEPS and policy() != "continue" and not allow_lower  # allow_lower: the user said so
    top = best_grade() if guard else None
    first = os.environ.get("DUBPOC_LLM_FIRST")
    lower: list[tuple[str, str]] = []  # held back: a lower grade than the best set-up model (M7e)
    failed: dict[tuple[str, str], Exception] = {}  # why each model failed (the reason the user is told)
    for rnd in range(rounds):
        quota_only = True
        for kind, model in chain(light):
            name = label(kind, model)
            if (kind == "gemini" and gemini_out(model)) or (skip and skip(name)):
                continue
            if guard and kind != first and lp.rank(lp.grade(kind, model)[0]) < lp.rank(top):
                if (kind, model) not in lower:
                    lower.append((kind, model))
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
                failed[(kind, model)] = e
                quota_only = quota_only and is_quota(e)
                if kind == "gemini":
                    GEMINI_FAIL[model] = why_failed(e)
                    if getattr(e, "code", None) == 429 or "RESOURCE_EXHAUSTED" in str(e):
                        mark_gemini_out(model)
                if kind == "groq" and "quota exhausted" in str(e):
                    GROQ_OUT.add("quota")
                    m = re.search(r"for (\d+) min", str(e))
                    lp.mark_out("groq", 60 * float(m[1]) if m else 3600, "quota")
                if isinstance(e, lp.QuotaOut):
                    OUT.add(kind)
                print(f"  {step}: {name}: {type(e).__name__}: {str(e)[:110]}")
                _meter(name, 1, False, step)  # a failed request still uses quota
        if quota_only:
            break
        if rnd + 1 < rounds:
            wait = 20 * (rnd + 1)
            print(f"  {step}: every provider failed; retrying in {wait}s...")
            time.sleep(wait)
    LOG.append({"step": step, "provider": "failed", "requests": 0})
    if lower:  # only a lower-grade model is left: the user decides (or the setting does)
        info = choice_info(step, lower, top, failed)
        print("LLM_CHOICE_JSON " + json.dumps(info), flush=True)  # read by the runner (core/runner.py)
        raise BestUnavailable(info)
    raise AllFailed(f"{step}: no provider answered ({type(last).__name__ if last else '-'}: {str(last)[:120]})",
                    failure_reasons(failed))


def _meter(provider: str, n: int, ok: bool, step: str) -> None:
    from .core.usage import record_llm  # noqa: PLC0415

    record_llm(provider, n, ok, step)


def summary() -> list[str]:
    by: dict[str, dict[str, int]] = {}
    for e in LOG:
        by.setdefault(e["step"], {})
        by[e["step"]][e["provider"]] = by[e["step"]].get(e["provider"], 0) + 1
    return [f"{step}: " + ", ".join(f"{p} x{n}" for p, n in ps.items()) for step, ps in by.items()]

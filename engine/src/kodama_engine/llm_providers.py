"""The language-model providers the user can choose from (M7d), their settings and plain-HTTP clients.

Kinds: gemini, groq, openai, anthropic, openrouter, custom (any OpenAI-compatible endpoint: Ollama, LM Studio,
vLLM, a company proxy…). The user needs only one. The order they are tried in is the user's
(`<app-data>/llm_settings.json`, `GET|PUT /v1/llm`); a kind is used only when it is set up (a key, or for
`custom` a URL). Free-tier limits are listed where the provider publishes them; everything else is learned
from 429 answers: a short wait is waited out, a long one takes the provider out until it resets
(`<app-data>/llm_quota.json`, also what the pre-flight counts with).

Stdlib only (urllib), like groq_rest. Keys travel only in request headers and are never logged.
"""

from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from typing import Any

UA = "kodama-engine/1"

# Published free-tier limits (Dec 2026; null = not published / pay as you go). rpm/rpd: requests per minute/day,
# tpm/tpd: tokens per minute/day. Unknown limits are handled by reacting to 429s.
KINDS: dict[str, dict[str, Any]] = {
    "gemini": {
        "label": "Google Gemini", "env": "GEMINI_API_KEY", "site": "aistudio.google.com", "free": True,
        "description": "Google's models. A free key from Google AI Studio is enough; the best results in our tests.",
        "limits": {"rpm": 10, "rpd": 250, "tpm": 250_000, "tpd": None},
    },
    "groq": {
        "label": "Groq", "env": "GROQ_API_KEY", "site": "console.groq.com", "free": True,
        "description": "Fast open models (gpt-oss-120b). Free key; small per-minute limits, so long videos wait a little.",
        "limits": {"rpm": 30, "rpd": 1000, "tpm": 8000, "tpd": 200_000},
    },
    "openai": {
        "label": "OpenAI", "env": "OPENAI_API_KEY", "site": "platform.openai.com", "free": False,
        "base": "https://api.openai.com/v1", "model": "gpt-5-mini",
        "description": "ChatGPT's models through your OpenAI API account (paid per use; not a ChatGPT subscription).",
        "limits": None,
    },
    "anthropic": {
        "label": "Anthropic Claude", "env": "ANTHROPIC_API_KEY", "site": "console.anthropic.com", "free": False,
        "base": "https://api.anthropic.com/v1", "model": "claude-haiku-5-5",
        "description": "Claude through your Anthropic API account (paid per use).",
        "limits": None,
    },
    "openrouter": {
        "label": "OpenRouter", "env": "OPENROUTER_API_KEY", "site": "openrouter.ai", "free": True,
        "base": "https://openrouter.ai/api/v1", "model": "openai/gpt-oss-120b:free",
        "description": "One key for many models, some free (models ending in \":free\").",
        "limits": {"rpm": 20, "rpd": 50, "tpm": None, "tpd": None},
        "limits_note": "Free models: 20 a minute and 50 a day (1,000 a day once you have bought $10 of credit).",
    },
    "custom": {
        "label": "Your own model server", "env": "CUSTOM_LLM_API_KEY", "site": None, "free": True,
        "base": None, "model": None, "key_optional": True,
        "description": "Any OpenAI-compatible server, e.g. Ollama or LM Studio on this computer.",
        "limits": None,
    },
}
DEFAULT_ORDER = ["gemini", "groq", "openrouter", "openai", "anthropic", "custom"]

# M7e: quality grades for script writing (adaptation, translation). Tested: on our test clips (the four Ippo scenes,
# New Challenger 24, Grand Blue, Digimon) Gemini flash wrote the best scripts, Groq's gpt-oss-120b good ones with
# more lines off length, Gemini flash-lite noticeably weaker ones. The rest is graded by model class until tested.
GRADES = ("basic", "good", "best")  # low -> high
GRADE_LABEL = {"best": "Best", "good": "Good", "basic": "Basic"}
FALLBACKS = ("ask", "wait", "continue")  # "When the best model isn't available" (script writing)
ASK_TIMEOUTS = (1, 5, 15)  # v1.0.4: "ask": minutes until the job continues with the next model by itself


def grade(kind: str, model: str | None) -> tuple[str, bool]:
    """(grade, tested) of a provider's model for script writing."""
    m = (model or "").lower()
    if "lite" in m or "nano" in m or re.search(r"\b(1b|3b|7b|8b|mini-?3b)\b", m):
        return "basic", kind == "gemini"
    if kind == "gemini":
        return ("best" if "flash" in m or "pro" in m or not m else "good"), True
    if kind == "groq":
        return ("good" if "120b" in m or not m else "basic"), "120b" in m or not m  # default: gpt-oss-120b
    if kind == "custom" and is_local(settings()["custom"]["url"]):
        return "basic", False  # small local models (LOCAL_NOTE)
    if re.search(r"opus|sonnet|gpt-5(?!-mini)|gpt-4\.1(?!-mini)|gemini-[\d.]+-(pro|flash)", m):
        return "best", False
    if re.search(r"haiku|mini|gpt-oss-120b|70b|72b|large", m):
        return "good", False
    return "basic", False


def grade_of_label(label: str | None) -> str | None:
    """The grade of a provider label as `llm.ask` returns it ("gemini-3.8-flash", "groq/openai/gpt-oss-120b")."""
    if not label:
        return None
    if label.startswith("gemini"):
        return grade("gemini", label)[0]
    kind, _, model = label.partition("/")
    return grade(kind, model)[0] if kind in KINDS else None


def rank(g: str | None) -> int:
    return GRADES.index(g) if g in GRADES else -1
LOCAL_NOTE = ("Models on your own computer are private and free, but small ones translate and shorten lines "
              "noticeably worse than Gemini or the large cloud models. For the best dub, keep a cloud model first.")
LOCAL_SERVERS = (  # what "detect" looks for on this computer
    {"id": "ollama", "name": "Ollama", "probe": "http://127.0.0.1:11434/api/tags", "url": "http://127.0.0.1:11434/v1"},
    {"id": "lmstudio", "name": "LM Studio", "probe": "http://127.0.0.1:1234/v1/models", "url": "http://127.0.0.1:1234/v1"},
)
_lock = threading.Lock()


# ------------------------------------------------------------------ settings
def _app_dir():
    from .core.appdata import app_dir  # noqa: PLC0415

    return app_dir()


def settings() -> dict:
    """{"order": [...], "models": {kind: model}, "custom": {"url", "model", "name"}} with defaults filled in."""
    p = _app_dir() / "llm_settings.json"
    try:
        raw = json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        raw = {}
    order = [k for k in raw.get("order") or [] if k in KINDS]
    order += [k for k in DEFAULT_ORDER if k not in order and k not in (raw.get("off") or [])]
    custom = raw.get("custom") if isinstance(raw.get("custom"), dict) else {}
    return {"order": order, "off": [k for k in raw.get("off") or [] if k in KINDS],
            "fallback": raw.get("fallback") if raw.get("fallback") in FALLBACKS else "ask",
            "ask_timeout_min": raw.get("ask_timeout_min") if raw.get("ask_timeout_min") in ASK_TIMEOUTS else 5,
            "models": {k: v for k, v in (raw.get("models") or {}).items() if k in KINDS and isinstance(v, str) and v},
            "custom": {"url": custom.get("url") or None, "model": custom.get("model") or None,
                       "name": custom.get("name") or None}}


class BadSettings(ValueError):
    pass


def put_settings(body: dict) -> dict:
    """PUT /v1/llm: any of order (kinds in use, first = tried first), models, custom. Others stay."""
    if not isinstance(body, dict):
        raise BadSettings("The body must be an object.")
    cur = settings()
    if "order" in body:
        order = body["order"]
        if not isinstance(order, list) or any(k not in KINDS for k in order) or len(set(order)) != len(order):
            raise BadSettings(f"order must list providers from: {', '.join(KINDS)}.")
        cur["order"], cur["off"] = list(order), [k for k in KINDS if k not in order]
    if "models" in body:
        m = body["models"]
        if not isinstance(m, dict) or any(k not in KINDS or (v is not None and not _short(v)) for k, v in m.items()):
            raise BadSettings("models must map a provider to a model name (or null for its default).")
        cur["models"] = {**cur["models"], **{k: v.strip() for k, v in m.items() if v}}
        for k, v in m.items():
            if not v:
                cur["models"].pop(k, None)
    if "fallback" in body:
        if body["fallback"] not in FALLBACKS:
            raise BadSettings("fallback must be ask, wait or continue.")
        cur["fallback"] = body["fallback"]
    if "ask_timeout_min" in body:
        if body["ask_timeout_min"] not in ASK_TIMEOUTS or isinstance(body["ask_timeout_min"], bool):
            raise BadSettings("ask_timeout_min must be 1, 5 or 15.")
        cur["ask_timeout_min"] = body["ask_timeout_min"]
    if "custom" in body:
        c = body["custom"]
        if not isinstance(c, dict):
            raise BadSettings("custom must be an object with url and model.")
        url = (c.get("url") or "").strip().rstrip("/") or None
        if url and not re.match(r"^https?://[^\s/]+(/\S*)?$", url):
            raise BadSettings("The server address must start with http:// or https://.")
        for f in ("model", "name"):
            if c.get(f) is not None and not _short(c[f]):
                raise BadSettings(f"custom {f} must be a short name.")
        cur["custom"] = {"url": url, "model": (c.get("model") or "").strip() or None, "name": (c.get("name") or "").strip() or None}
    with _lock:
        (_app_dir() / "llm_settings.json").write_text(json.dumps(cur, indent=2) + "\n")
    return cur


def _short(v) -> bool:
    return isinstance(v, str) and 0 < len(v.strip()) <= 200 and "\n" not in v


def key(kind: str) -> str | None:
    from .providers.remote import env_value  # noqa: PLC0415  (os.environ first, then .env)

    return env_value(KINDS[kind]["env"]) or None


def is_local(url: str | None) -> bool:
    return bool(url) and bool(re.match(r"^https?://(127\.0\.0\.1|localhost|\[::1\]|0\.0\.0\.0)(:\d+)?(/|$)", url or ""))


def model_for(kind: str, s: dict | None = None) -> str | None:
    s = s or settings()
    if kind == "custom":
        return s["custom"]["model"]
    return s["models"].get(kind) or KINDS[kind].get("model")


def configured(kind: str, s: dict | None = None) -> bool:
    """Set up enough to be asked: a key, or for custom a URL and a model."""
    s = s or settings()
    if kind == "custom":
        return bool(s["custom"]["url"] and s["custom"]["model"])
    return bool(key(kind))


# ------------------------------------------------------------------ quota state (429s)
def _quota_file():
    return _app_dir() / "llm_quota.json"


def quota_state() -> dict:
    try:
        d = json.loads(_quota_file().read_text())
    except (OSError, json.JSONDecodeError):
        return {}
    now = time.time()
    return {k: v for k, v in d.items() if isinstance(v, dict) and float(v.get("until") or 0) > now}


def mark_out(kind: str, seconds: float, why: str) -> None:
    """The provider said its quota is gone for `seconds`: skip it until then (also across jobs)."""
    with _lock:
        d = quota_state()
        d[kind] = {"until": time.time() + max(60.0, seconds), "why": why}
        try:
            _quota_file().write_text(json.dumps(d, indent=2) + "\n")
        except OSError:
            pass


def out_until(kind: str) -> float | None:
    v = quota_state().get(kind)
    return float(v["until"]) if v else None


# ------------------------------------------------------------------ HTTP
class LLMHTTPError(RuntimeError):
    def __init__(self, msg: str, code: int = 0, retry_after: float | None = None):
        super().__init__(msg)
        self.code, self.retry_after = code, retry_after


class QuotaOut(LLMHTTPError):
    """A 429 with a long wait: the daily (or monthly) quota, not the per-minute one."""


def _post(url: str, headers: dict, body: dict, timeout: float = 180) -> dict:
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "User-Agent": UA, **headers})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 - provider URLs only
            return json.load(r)
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            j = json.loads(e.read().decode(errors="replace"))
            err = j.get("error")
            detail = (err.get("message") if isinstance(err, dict) else err) or ""
        except Exception:  # noqa: BLE001
            pass
        ra = e.headers.get("retry-after") if e.headers else None
        try:
            wait = float(ra) if ra else None
        except ValueError:
            wait = None
        raise LLMHTTPError(f"HTTP {e.code} {str(detail)[:160]}".strip(), e.code, wait) from e
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise LLMHTTPError(f"could not connect ({getattr(e, 'reason', e)})") from e


def _with_retries(kind: str, call, log=print):
    """Short 429 waits (≤ 60 s) are waited out; a long one (or a 429 without a time on the third try) marks the
    provider out of quota. 5xx and connection errors are retried twice."""
    for attempt in range(4):
        try:
            return call()
        except LLMHTTPError as e:
            if e.code == 429:
                wait = e.retry_after
                if wait is not None and wait > 60:
                    mark_out(kind, wait, "quota")
                    raise QuotaOut(f"{KINDS[kind]['label']}: quota used up for {wait / 60:.0f} min", 429, wait) from e
                if attempt == 3:
                    mark_out(kind, 15 * 60, "rate limited")
                    raise QuotaOut(f"{KINDS[kind]['label']}: still rate limited", 429, 900) from e
                wait = wait or 10 * (attempt + 1)
                log(f"{kind}: HTTP 429, waiting {wait:.0f}s")
                time.sleep(wait)
                continue
            if (e.code >= 500 or e.code == 0) and attempt < 2:
                time.sleep(3)
                continue
            raise
    raise LLMHTTPError("rate limited too long", 429)


def _parse_json(text: str) -> dict:
    t = (text or "").strip()
    m = re.search(r"```(?:json)?\s*(.*?)```", t, re.S)
    if m:
        t = m.group(1).strip()
    if not t.startswith("{"):
        a, b = t.find("{"), t.rfind("}")
        if a >= 0 and b > a:
            t = t[a:b + 1]
    return json.loads(t)


def openai_json(kind: str, system: str | None, user: str, schema: dict, name: str, temperature: float,
                max_tokens: int, log=print) -> dict:
    """OpenAI, OpenRouter or any OpenAI-compatible server (chat completions). Structured output with a JSON
    schema; servers that refuse it (older local servers) get JSON mode with the schema in the prompt."""
    from groq_rest import strict_schema  # noqa: PLC0415  (on sys.path through kodama_engine.llm)

    s = settings()
    base = (s["custom"]["url"] if kind == "custom" else KINDS[kind]["base"]).rstrip("/")
    model = model_for(kind, s)
    k = key(kind)
    headers = {"Authorization": f"Bearer {k}"} if k else {}
    if kind == "openrouter":
        headers |= {"X-Title": "Kodama"}
    msgs = ([{"role": "system", "content": system}] if system else []) + [{"role": "user", "content": user}]
    body: dict[str, Any] = {"model": model, "messages": msgs, "temperature": temperature,
                            "response_format": {"type": "json_schema",
                                                "json_schema": {"name": name, "strict": True, "schema": strict_schema(schema)}}}
    body["max_completion_tokens" if kind == "openai" else "max_tokens"] = max_tokens
    if kind == "openai":
        body.pop("temperature")  # reasoning models accept only the default
    local = kind == "custom"

    def call(b):
        d = _post(base + "/chat/completions", headers, b, timeout=600 if local else 180)
        return _parse_json(d["choices"][0]["message"]["content"] or "")

    try:
        return _with_retries(kind, lambda: call(body), log)
    except LLMHTTPError as e:
        if e.code not in (400, 422) or not ("response_format" in str(e) or "json_schema" in str(e) or local):
            raise
    # JSON mode + the schema in words (servers without structured output)
    hint = "Answer with JSON only, matching this JSON schema:\n" + json.dumps(strict_schema(schema))
    msgs2 = [{"role": "system", "content": ((system or "") + "\n\n" + hint).strip()}, {"role": "user", "content": user}]
    body2 = {**body, "messages": msgs2, "response_format": {"type": "json_object"}}
    return _with_retries(kind, lambda: call(body2), log)


def anthropic_json(system: str | None, user: str, schema: dict, name: str, temperature: float, max_tokens: int,
                   log=print) -> dict:
    """Claude through the Messages API: the answer is the input of one forced tool call (a JSON schema)."""
    s = settings()
    body = {"model": model_for("anthropic", s), "max_tokens": max_tokens, "temperature": temperature,
            "messages": [{"role": "user", "content": user}],
            "tools": [{"name": name, "description": "Return the answer.", "input_schema": _plain_schema(schema)}],
            "tool_choice": {"type": "tool", "name": name}}
    if system:
        body["system"] = system
    headers = {"x-api-key": key("anthropic") or "", "anthropic-version": "2023-06-01"}

    def call():
        d = _post(KINDS["anthropic"]["base"] + "/messages", headers, body)
        for part in d.get("content") or []:
            if part.get("type") == "tool_use":
                return part.get("input") or {}
        raise LLMHTTPError("no structured answer")

    return _with_retries("anthropic", call, log)


def _plain_schema(schema: dict) -> dict:
    """pydantic's schema with $defs inlined (tool input schemas must be self-contained objects)."""
    defs = schema.get("$defs", {})

    def fix(n):
        if isinstance(n, dict):
            if "$ref" in n:
                return fix(defs[n["$ref"].split("/")[-1]])
            return {k: fix(v) for k, v in n.items() if k not in ("$defs", "title")}
        if isinstance(n, list):
            return [fix(x) for x in n]
        return n

    return fix(schema)


# ------------------------------------------------------------------ test + detect
def _get(url: str, headers: dict, timeout: float = 15) -> tuple[int, str, Any]:
    req = urllib.request.Request(url, headers={"User-Agent": UA, **headers})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310
            raw = r.read()
            try:
                return r.status, "", json.loads(raw)
            except json.JSONDecodeError:
                return r.status, "", None
    except urllib.error.HTTPError as e:
        try:
            j = json.loads(e.read().decode(errors="replace"))
            err = j.get("error")
            msg = (err.get("message") if isinstance(err, dict) else err) or ""
        except Exception:  # noqa: BLE001
            msg = ""
        return e.code, str(msg or e.reason)[:200], None
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        return 0, str(getattr(e, "reason", e))[:200], None


def detect_local(timeout: float = 0.6) -> list[dict]:
    """Ollama / LM Studio running on this computer, with the models they have."""
    out = []
    for srv in LOCAL_SERVERS:
        code, _, d = _get(srv["probe"], {}, timeout)
        if code != 200 or not isinstance(d, dict):
            continue
        models = [m.get("name") or m.get("model") for m in d.get("models") or []] if srv["id"] == "ollama" \
            else [m.get("id") for m in d.get("data") or []]
        out.append({"id": srv["id"], "name": srv["name"], "url": srv["url"], "models": [m for m in models if m]})
    return out


def test(kind: str) -> dict:
    """POST /v1/providers/{kind}/test for the kinds without a test of their own (gemini/groq are in core.setup)."""
    def ok(msg):
        return {"id": kind, "ok": True, "message": msg, "action": None}

    def bad(code, msg, action):
        return {"id": kind, "ok": False, "code": code, "message": msg, "action": action}

    info = KINDS[kind]
    s = settings()
    if kind == "custom":
        url = s["custom"]["url"]
        if not url:
            return bad("not_set_up", "No server address yet.", "Enter the address of the server (Ollama: http://127.0.0.1:11434/v1).")
        k = key("custom")
        code, msg, d = _get(url.rstrip("/") + "/models", {"Authorization": f"Bearer {k}"} if k else {}, 8)
        if code == 0:
            return bad("unreachable", f"Nothing answers at {url}.", "Start the server (e.g. open Ollama), then press Test again.")
        if code in (401, 403):
            return bad("key_rejected", "The server refused the key.", "Check the key, or leave it empty for a local server.")
        if code != 200:
            return bad("unreachable", f"The server answered with an error ({msg or code}).", "Check the address; it usually ends in /v1.")
        names = [m.get("id") for m in (d or {}).get("data") or [] if isinstance(m, dict)]
        model = s["custom"]["model"]
        if not model:
            return bad("not_set_up", "The server answers. Choose a model.", "Pick one of: " + ", ".join(names[:6]) + "." if names else "Enter a model name.")
        if names and model not in names:
            return bad("model_missing", f"The server has no model called {model}.", "Pick one of: " + ", ".join(names[:6]) + ".")
        return ok(f"The server answers and has {model}.")
    k = key(kind)
    if not k:
        return bad("key_missing", f"No {info['label']} API key.", f"Get a key at {info['site']} and add it here.")
    if kind == "openai":
        code, msg, _ = _get(info["base"] + "/models", {"Authorization": f"Bearer {k}"})
    elif kind == "anthropic":
        code, msg, _ = _get(info["base"] + "/models", {"x-api-key": k, "anthropic-version": "2023-06-01"})
    else:  # openrouter: the key's own info (also its limits)
        code, msg, _ = _get(info["base"] + "/key", {"Authorization": f"Bearer {k}"})
    if code == 200:
        return ok(f"{info['label']} accepted the key.")
    if code in (400, 401, 403):
        return bad("key_rejected", f"{info['label']} refused the key{': ' + msg if msg else ''}.",
                   f"Check the key (copy it again from {info['site']}).")
    return bad("unreachable", f"Could not reach {info['label']} ({msg or code}).", "Check the internet connection and try again.")


# ------------------------------------------------------------------ for the API
def limits_text(kind: str) -> str | None:
    info = KINDS[kind]
    if info.get("limits_note"):
        return info["limits_note"]
    lim = info.get("limits")
    if kind == "custom":
        return "No limits: it runs on your own server."
    if not lim:
        return "Paid per use, no free tier. Kodama slows down by itself if the provider asks it to."
    parts = []
    if lim.get("rpm"):
        parts.append(f"{lim['rpm']} requests a minute")
    if lim.get("rpd"):
        parts.append(f"{lim['rpd']:,} a day")
    if lim.get("tpm"):
        parts.append(f"{lim['tpm']:,} tokens a minute")
    return "Free tier: " + ", ".join(parts) + "." if parts else None


def describe(meter=None) -> dict:
    """GET /v1/llm."""
    from .core.usage import Meter  # noqa: PLC0415

    s = settings()
    m = meter or Meter()
    out = []
    for kind in list(s["order"]) + [k for k in KINDS if k not in s["order"]]:
        info = KINDS[kind]
        until = out_until(kind)
        local = kind == "custom" and is_local(s["custom"]["url"])
        out.append({
            "id": kind, "label": info["label"], "description": info["description"], "site": info.get("site"),
            "key_name": kind, "needs_key": not info.get("key_optional"), "on": kind in s["order"],
            "configured": configured(kind, s), "has_key": bool(key(kind)),
            "model": model_for(kind, s), "default_model": info.get("model"),
            "free": info["free"], "limits": info.get("limits"), "limits_text": limits_text(kind),
            "quality_note": LOCAL_NOTE if local else None, "local": local,
            "requests_today": m.llm_family_today(kind),
            "out_until": until,
            **dict(zip(("grade", "grade_tested"), grade(kind, model_for(kind, s) or info.get("model")))),
        })
    ready = [p["id"] for p in out if p["on"] and p["configured"]]
    return {"providers": out, "order": s["order"], "custom": s["custom"], "ready": ready, "fallback": s["fallback"],
            "ask_timeout_min": s["ask_timeout_min"]}

"""API keys handed over by the app (PUT /v1/keys, docs/API.md): kept in this process's memory only.

They go into os.environ, so every step the engine runs (prepare, the LLM chain, the Colab key file,
Kaggle, the Mac-side rewrite pass) finds them where it already looks, before any value in `.env`.
Child processes inherit them through their environment, never through a command line. They are
never written to disk, logged, or returned by the API (only which keys are set, and from where).
"""

from __future__ import annotations

import os
import threading

NAMES = {"gemini": "GEMINI_API_KEY", "groq": "GROQ_API_KEY", "openai": "OPENAI_API_KEY",
         "anthropic": "ANTHROPIC_API_KEY", "openrouter": "OPENROUTER_API_KEY", "custom": "CUSTOM_LLM_API_KEY",
         "kaggle": "KAGGLE_API_TOKEN"}
_lock = threading.Lock()
_from_app: set[str] = set()
_before: dict[str, str | None] = {}  # the value (e.g. from .env) an app key replaced; back when cleared


class BadKey(ValueError):
    pass


def put(values: dict) -> dict:
    """{"gemini": "...", "groq": null, ...}: a string sets the key, null or "" clears the app's value."""
    if not isinstance(values, dict) or not values:
        raise BadKey("\"keys\" must be an object such as {\"gemini\": \"...\"}.")
    unknown = sorted(set(values) - set(NAMES))
    if unknown:
        raise BadKey(f"Unknown key name(s): {', '.join(unknown)}. Known: {', '.join(NAMES)}.")
    for name, v in values.items():
        if v is not None and not isinstance(v, str):
            raise BadKey(f"\"{name}\" must be a string or null.")
        if isinstance(v, str) and (len(v) > 4096 or any(c in v for c in "\r\n\0")):
            raise BadKey(f"\"{name}\" does not look like an API key.")
    with _lock:
        for name, v in values.items():
            env = NAMES[name]
            v = (v or "").strip()
            if v:
                if env not in _from_app:
                    _before[env] = os.environ.get(env)
                    _from_app.add(env)
                os.environ[env] = v
            elif env in _from_app:
                _from_app.discard(env)
                old = _before.pop(env, None)
                if old:
                    os.environ[env] = old
                else:
                    os.environ.pop(env, None)
    return status()


def status() -> dict:
    """Which keys are set and where from: "app", "env" (the environment / .env) or null. Never the values."""
    from ..providers.remote import env_value  # noqa: PLC0415

    with _lock:
        return {name: ("app" if env in _from_app else "env" if env_value(env) else None) for name, env in NAMES.items()}

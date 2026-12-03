"""Minimal Groq client (OpenAI-compatible chat API, stdlib only), shared by the Mac and the
Colab worker. JSON output is enforced with a strict JSON schema.

Free-plan limits (per account): about 30 requests and 8,000 tokens per minute. The client
keeps a one-minute budget itself, reads Groq's x-ratelimit-* headers, and waits on a 429
for as long as Groq says (retry-after). The key is only ever sent in the request header."""

from __future__ import annotations

import json
import re
import time
import urllib.error
import urllib.request
from collections import deque

MODEL = "openai/gpt-oss-120b"  # strongest text model on Groq's free plan with strict JSON schema output
URL = "https://api.groq.com/openai/v1/chat/completions"
RPM, TPM = 30, 8000
TPM_SAFE = int(TPM * 0.85)  # our own estimate is rough: keep a margin
REQUEST_MAX = 7000  # one request (prompt + answer + reasoning) must stay below the per-minute budget
REASONING = "low"  # gpt-oss reasoning tokens count against the budget


class TooLarge(Exception):
    """The request alone does not fit the per-minute token budget: split it."""


def est_tokens(text: str) -> int:
    return len(text) // 3 + 1  # ~3 characters per token for English + JSON (deliberately high)


_sent: deque = deque()  # (time, tokens) of requests in the last minute
_server_wait_until = 0.0


def _wait_for_budget(tokens: int, log) -> None:
    global _server_wait_until
    while True:
        now = time.time()
        while _sent and now - _sent[0][0] > 60:
            _sent.popleft()
        used = sum(t for _, t in _sent)
        wait = max(0.0, _server_wait_until - now)
        if not wait and len(_sent) < RPM and used + tokens <= TPM_SAFE:
            return
        if not wait:
            wait = max(0.5, 60 - (now - _sent[0][0])) if _sent else 1.0
        log(f"groq: waiting {wait:.0f}s for the free-plan rate limit ({used} tokens in the last minute)")
        time.sleep(min(wait, 60))
        _server_wait_until = 0.0


def _seconds(s: str | None) -> float:
    """'7.66s', '2m59.56s', '120ms' -> seconds."""
    if not s:
        return 0.0
    total = 0.0
    for v, unit in re.findall(r"([\d.]+)(ms|m|s|h)", s):
        total += float(v) * {"ms": 0.001, "s": 1, "m": 60, "h": 3600}[unit]
    return total


def strict_schema(schema: dict) -> dict:
    """Groq strict mode: every object has additionalProperties false and lists all its
    properties as required. Inlines pydantic's $defs (refs are allowed, inlining is simpler)."""
    defs = schema.get("$defs", {})

    def fix(node):
        if isinstance(node, dict):
            if "$ref" in node:
                return fix(defs[node["$ref"].split("/")[-1]])
            node = {k: fix(v) for k, v in node.items() if k not in ("$defs", "title", "default")}
            if node.get("type") == "object":
                node["additionalProperties"] = False
                node["required"] = list(node.get("properties", {}))
            return node
        if isinstance(node, list):
            return [fix(x) for x in node]
        return node

    return fix(schema)


def chat_json(system: str | None, user: str, schema: dict, key: str, name: str = "answer", temperature: float = 0.0,
              max_tokens: int = 4000, log=print, deadline: float | None = None) -> dict:
    """One structured answer (parsed JSON). Raises TooLarge, or RuntimeError on failure."""
    msgs = ([{"role": "system", "content": system}] if system else []) + [{"role": "user", "content": user}]
    need = est_tokens((system or "") + user) + max_tokens
    if need > REQUEST_MAX:
        raise TooLarge(f"about {need} tokens")
    body = json.dumps({"model": MODEL, "messages": msgs, "temperature": temperature, "reasoning_effort": REASONING,
                       "max_completion_tokens": max_tokens,
                       "response_format": {"type": "json_schema",
                                           "json_schema": {"name": name, "strict": True, "schema": strict_schema(schema)}},
                       }).encode()
    global _server_wait_until
    for attempt in range(4):
        _wait_for_budget(min(need, TPM_SAFE), log)
        if deadline and time.time() > deadline:
            raise RuntimeError("out of time")
        req = urllib.request.Request(URL, data=body, method="POST",
                                     headers={"Content-Type": "application/json", "Authorization": f"Bearer {key}",
                                              "User-Agent": "dubpoc"})
        _sent.append((time.time(), min(need, TPM_SAFE)))
        try:
            timeout = 120 if not deadline else max(5.0, min(120, deadline - time.time()))
            with urllib.request.urlopen(req, timeout=timeout) as r:
                d = json.load(r)
                rem, reset = r.headers.get("x-ratelimit-remaining-tokens"), r.headers.get("x-ratelimit-reset-tokens")
            used = (d.get("usage") or {}).get("total_tokens")
            if used:  # replace our estimate with what Groq counted
                _sent[-1] = (_sent[-1][0], int(used))
            if rem is not None and int(float(rem)) < 1500:
                _server_wait_until = time.time() + _seconds(reset)
            return json.loads(d["choices"][0]["message"]["content"])
        except urllib.error.HTTPError as e:
            if e.code == 429:
                wait = float(e.headers.get("retry-after") or 0) or _seconds(e.headers.get("x-ratelimit-reset-tokens")) or 10
                if wait > 120:  # the daily quota, not the per-minute one
                    raise RuntimeError(f"HTTP 429: quota exhausted for {wait / 60:.0f} min") from e
                log(f"groq: HTTP 429, waiting {wait:.0f}s")
                _server_wait_until = time.time() + wait + 1
                continue
            if e.code == 413:
                raise TooLarge("HTTP 413") from e
            detail = ""
            try:
                detail = json.loads(e.read().decode())["error"]["message"][:150]
            except Exception:  # noqa: BLE001
                pass
            if e.code in (500, 502, 503) and attempt < 2:
                log(f"groq: HTTP {e.code}, retrying")
                time.sleep(5)
                continue
            raise RuntimeError(f"HTTP {e.code} {detail}") from e
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, KeyError) as e:
            if attempt < 2:
                time.sleep(5)
                continue
            raise RuntimeError(type(e).__name__) from e
    raise RuntimeError("rate limited too long")

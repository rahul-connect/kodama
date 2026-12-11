"""M7d: what the user's language models and GPU quota still allow, and when each one resets.

Used by the pre-flight ("About 15 of 23 min can be dubbed today; the rest continues automatically after 01:00")
and by the automatic resume of jobs that stopped on a quota (`resume_at`).

LLM limits per provider: requests and tokens per minute and per day. The published free-tier numbers are in
`llm_providers.KINDS`; `<app-data>/limits.json` can override them (`llm_requests_per_day`, and `llm_limits`:
{kind: {"rpm", "rpd", "tpm", "tpd"}}). Requests are metered (`usage.Meter`); tokens are not reported by every
provider, so tokens used today are estimated from the requests (TOKENS_AVG each). A provider a long 429 took out
(`llm_providers.out_until`) has nothing left until then.

Resets: Gemini at midnight Pacific time (Google's rule), the others at midnight UTC; GPU quotas by their period
(Kaggle weekly: Monday 00:00 UTC, Colab monthly: the 1st, UTC).
"""

from __future__ import annotations

import math
import time
from datetime import datetime, timedelta, timezone

from .. import llm_providers as lp
from .usage import Meter, limits, period_start

# estimated tokens per request (prompt + answer), by step; the dub script sends ~90 lines with context
TOKENS = {"script": 14_000, "fixes": 6_000, "names": 4_000, "speakers": 6_000, "judge": 3_000, "rewrite": 2_500}
TOKENS_AVG = 6_000  # for requests already made today (their tokens are not metered)
PACIFIC = {"gemini"}


def _pacific():
    try:
        from zoneinfo import ZoneInfo  # noqa: PLC0415

        return ZoneInfo("America/Los_Angeles")
    except Exception:  # noqa: BLE001 - no tz database (some Windows Pythons): standard time
        return timezone(timedelta(hours=-8))


def next_reset(period: str, now: float | None = None, kind: str | None = None) -> float:
    """The next start of a quota period (day / week / month) as a unix time."""
    now = time.time() if now is None else now
    if period == "day" and kind in PACIFIC:
        d = datetime.fromtimestamp(now, _pacific())
        nxt = (d + timedelta(days=1)).replace(hour=0, minute=0, second=0, microsecond=0)
        return nxt.timestamp()
    start = datetime.fromtimestamp(period_start(period, now), timezone.utc)
    if period == "day":
        nxt = start + timedelta(days=1)
    elif period == "week":
        nxt = start + timedelta(days=7)
    else:
        nxt = (start.replace(day=28) + timedelta(days=4)).replace(day=1)
    return nxt.timestamp()


def at_when(ts: float, now: float | None = None) -> str:
    """`when` for a sentence: "at 13:30", "tomorrow at 01:00", "on Monday 05:30"."""
    w = when(ts, now)
    if w[:1].isdigit():
        return f"at {w}"
    return f"tomorrow at {w.split()[1]}" if w.startswith("tomorrow ") else f"on {w}"


def when(ts: float, now: float | None = None) -> str:
    """A reset time in the user's own clock: "01:00", "tomorrow 01:00", "Monday 05:30", "1 Jan 05:30"."""
    now = time.time() if now is None else now
    d, n = datetime.fromtimestamp(ts), datetime.fromtimestamp(now)
    hm = d.strftime("%H:%M")
    days = (d.date() - n.date()).days
    if days <= 0:
        return hm
    if days == 1:
        return f"tomorrow {hm}"
    if days < 7:
        return f"{d.strftime('%A')} {hm}"
    return f"{d.day} {d.strftime('%b')} {hm}"


# ------------------------------------------------------------------ language models
def llm_limits(kind: str) -> dict:
    """{"rpm", "rpd", "tpm", "tpd"} for one provider (None = no limit known)."""
    pub = dict(lp.KINDS.get(kind, {}).get("limits") or {})
    lim = limits()
    if kind in (lim.get("llm_requests_per_day") or {}):
        pub["rpd"] = lim["llm_requests_per_day"][kind]
    pub.update((lim.get("llm_limits") or {}).get(kind) or {})
    return {k: pub.get(k) for k in ("rpm", "rpd", "tpm", "tpd")}


def llm_capacity(kinds: list[str], meter: Meter | None = None, now: float | None = None) -> list[dict]:
    """What each provider in `kinds` (the user's order, set up ones) still allows today."""
    now = time.time() if now is None else now
    meter = meter or Meter()
    out = []
    for kind in kinds:
        lim = llm_limits(kind)
        used = meter.llm_family_today(kind, now)
        req_left = None if lim["rpd"] is None else max(0, int(lim["rpd"]) - used)
        tok_left = None if lim["tpd"] is None else max(0, int(lim["tpd"]) - used * TOKENS_AVG)
        reset = next_reset("day", now, kind)
        until = lp.out_until(kind)
        if until and until > now:  # a long 429: nothing until then
            req_left, tok_left, reset = 0, (0 if tok_left is not None else None), until
        out.append({"provider": kind, "label": lp.KINDS.get(kind, {}).get("label", kind),
                    "requests_per_day": lim["rpd"], "requests_left": req_left,
                    "tokens_per_day": lim["tpd"], "tokens_left": tok_left,
                    "requests_per_minute": lim["rpm"], "tokens_per_minute": lim["tpm"],
                    "resets_at": round(reset), "out_until": until if until and until > now else None})
    return out


def requests_possible(cap: dict, tokens_per_request: int) -> int | None:
    """How many requests of this size one provider can still answer today (None: no known limit)."""
    r, t = cap["requests_left"], cap["tokens_left"]
    if r is None and t is None:
        return None
    by_tok = None if t is None else t // max(1, tokens_per_request)
    return by_tok if r is None else r if by_tok is None else min(r, by_tok)


def total_possible(caps: list[dict], tokens_per_request: int) -> int | None:
    n = 0
    for c in caps:
        p = requests_possible(c, tokens_per_request)
        if p is None:
            return None
        n += p
    return n


def minute_wait_s(caps: list[dict], requests: int, tokens: int) -> float:
    """Extra time the per-minute limits of the first provider add (requests above what a minute allows wait)."""
    if not caps or requests <= 0:
        return 0.0
    c = caps[0]
    mins = 0.0
    if c["requests_per_minute"]:
        mins = max(mins, requests / c["requests_per_minute"])
    if c["tokens_per_minute"]:
        mins = max(mins, tokens / c["tokens_per_minute"])
    return max(0.0, mins - 1.0) * 60  # the first minute is free


def first_reset(caps: list[dict]) -> float | None:
    resets = [c["resets_at"] for c in caps if c["requests_left"] == 0 or c["tokens_left"] == 0]
    return min(resets) if resets else (min(c["resets_at"] for c in caps) if caps else None)


def configured_kinds() -> list[str]:
    try:
        s = lp.settings()
        return [k for k in s["order"] if lp.configured(k, s)]
    except Exception:  # noqa: BLE001
        return []


# ------------------------------------------------------------------ GPU
def gpu_reset(provider: str, meter: Meter | None = None, now: float | None = None) -> float | None:
    meter = meter or Meter()
    q = meter.quota(provider)
    return next_reset(q["per"], now) if q else None


def resume_time(code: str, provider: str | None = None, meter: Meter | None = None,
                now: float | None = None) -> tuple[float | None, str]:
    """When a job that stopped with `code` can go on by itself, and what it waits for (plain words)."""
    now = time.time() if now is None else now
    if code == "llm_quota":
        caps = llm_capacity(configured_kinds(), meter, now)
        out = [c for c in caps if c["out_until"]] or caps
        if not out:
            return now + 3600, "the language model's limit"
        c = min(out, key=lambda c: c["resets_at"])
        return float(c["resets_at"]), f"{c['label']}'s daily limit"
    if code == "gpu_quota_exhausted" and provider:
        ts = gpu_reset(provider, meter, now)
        name = {"colab": "Colab", "kaggle": "Kaggle", "manual": "Colab"}.get(provider, provider)
        return ts, f"the {name} GPU quota"
    return None, ""


def ceil_div(a: float, b: float) -> int:
    return math.ceil(a / b) if b else 0

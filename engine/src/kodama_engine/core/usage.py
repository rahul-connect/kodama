"""Usage meter: LLM requests per provider per day; GPU hours per provider, and each GPU
provider's own quota unit (Colab Pro: compute units per month; Kaggle: hours per week).

Stored in the job store's `usage` table. Free-plan limits are not published reliably, so
they live in <app-data>/limits.json (written with defaults on first use) for the user to
edit. Days, weeks (Monday start) and months are counted in UTC.
"""

from __future__ import annotations

import json
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

from .appdata import app_dir, connect, db_path

DEFAULT_LIMITS = {
    "_note": "Edit to match your accounts. llm_requests_per_day: per LLM model (an exact provider name wins "
             "over its family: gemini / gemini-lite / groq). gpu_quota: per GPU provider, in its own unit "
             "(null = no limit). Colab Pro: 100 compute units a month; units used per GPU hour depend on the "
             "GPU type. 'manual' runs the notebook on your own Colab account, so it uses Colab's units.",
    "llm_requests_per_day": {"gemini": 250, "gemini-lite": 1000, "groq": 1000, "openrouter": 50,
                             "openai": None, "anthropic": None, "custom": None},
    "llm_limits": {},  # M7d: {provider: {"rpm", "rpd", "tpm", "tpd"}} over the published free-tier limits
    "gpu_quota": {
        "colab": {"unit": "compute units", "per": "month", "limit": 100,
                  "units_per_hour": {"Tesla T4": 1.8, "NVIDIA L4": 1.7, "default": 2.0}},
        "kaggle": {"unit": "hours", "per": "week", "limit": 30},
        "local": None,
    },
    "gpu_shares_quota": {"manual": "colab"},
}
RESETS = {"week": "Monday 00:00 UTC", "month": "the 1st of the month (UTC)", "day": "midnight UTC"}


def limits() -> dict:
    p = app_dir() / "limits.json"
    if not p.exists():
        p.write_text(json.dumps(DEFAULT_LIMITS, indent=2) + "\n")
    try:
        user = json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        return DEFAULT_LIMITS
    return {k: {**v, **user.get(k, {})} if isinstance(v, dict) else user.get(k, v) for k, v in DEFAULT_LIMITS.items()}


def llm_family(provider: str) -> str:
    """gemini / gemini-lite / groq / openai / anthropic / openrouter / custom (M7d)."""
    head = provider.split("/", 1)[0]
    if head in ("groq", "openai", "anthropic", "openrouter", "custom"):
        return head
    return "gemini-lite" if "lite" in provider else "gemini"


def _utc(ts: float | None = None) -> datetime:
    return datetime.fromtimestamp(ts if ts is not None else time.time(), timezone.utc)


def period_start(period: str, now: float | None = None) -> float:
    d = _utc(now).replace(hour=0, minute=0, second=0, microsecond=0)
    if period == "day":
        pass
    elif period == "week":
        d -= timedelta(days=d.weekday())
    elif period == "month":
        d = d.replace(day=1)
    else:
        raise ValueError(period)
    return d.timestamp()


class Meter:
    def __init__(self, path: Path | None = None):
        path = Path(path or db_path())
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = connect(path)  # WAL + synchronous=FULL, like the job store
        self.db.execute("CREATE TABLE IF NOT EXISTS usage (id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, "
                        "day TEXT NOT NULL, kind TEXT NOT NULL, provider TEXT NOT NULL, amount REAL NOT NULL, "
                        "job_id TEXT, note TEXT)")

    def close(self) -> None:
        self.db.close()

    def record(self, kind: str, provider: str, amount: float, job_id: str | None = None, note: str | None = None,
               ts: float | None = None) -> None:
        ts = time.time() if ts is None else ts
        self.db.execute("INSERT INTO usage (ts, day, kind, provider, amount, job_id, note) VALUES (?,?,?,?,?,?,?)",
                        (ts, _utc(ts).date().isoformat(), kind, provider, amount, job_id, note))

    def total(self, kind: str, provider: str | None = None, period: str = "day", now: float | None = None) -> float:
        q = "SELECT COALESCE(SUM(amount), 0) FROM usage WHERE kind = ? AND ts >= ?"
        args: list = [kind, period_start(period, now)]
        if provider:
            q += " AND provider = ?"
            args.append(provider)
        return float(self.db.execute(q, args).fetchone()[0])

    def by_provider(self, kind: str, period: str, now: float | None = None) -> dict[str, float]:
        rows = self.db.execute("SELECT provider, SUM(amount) FROM usage WHERE kind = ? AND ts >= ? GROUP BY provider",
                               (kind, period_start(period, now))).fetchall()
        return {p: float(a) for p, a in rows}

    # ---- LLM
    def llm_today(self, provider: str, now: float | None = None) -> int:
        return int(self.total("llm", provider, "day", now))

    def llm_family_today(self, family: str, now: float | None = None) -> int:
        """Requests today of every model of one provider (gemini counts its lite model too)."""
        fams = {family, "gemini-lite"} if family == "gemini" else {family}
        return int(sum(a for p, a in self.by_provider("llm", "day", now).items() if llm_family(p) in fams))

    def llm_limit(self, provider: str) -> int | None:
        lim = limits()["llm_requests_per_day"]
        return lim.get(provider, lim.get(llm_family(provider)))

    def llm_left(self, providers: list[str], now: float | None = None) -> int | None:
        """Requests left today over a fallback chain (any provider in it can answer)."""
        left = 0
        for p in providers:
            lim = self.llm_limit(p)
            if lim is None:
                return None
            left += max(0, lim - self.llm_today(p, now))
        return left

    # ---- GPU
    def gpu_quota_key(self, provider: str) -> str:
        return limits().get("gpu_shares_quota", {}).get(provider, provider)

    def quota(self, provider: str) -> dict | None:
        """{"unit", "per", "limit", ...} of the quota this provider uses, or None (not metered). Colab's monthly
        limit comes from the user's plan once chosen (GPU settings `colab_plan`: Free none (`limit` None), Pro 100,
        Pro+ 500)."""
        key = self.gpu_quota_key(provider)
        q = limits()["gpu_quota"].get(key)
        if q and key == "colab":
            from .colab_share import COLAB_PLANS, settings  # noqa: PLC0415 (colab_share imports this module)
            if (plan := settings()["colab_plan"]) in COLAB_PLANS:
                q = {**q, "limit": COLAB_PLANS[plan]}
        return q

    def usage(self, provider: str, now: float | None = None) -> dict | None:
        """What Kodama itself used of this provider's quota this period (GET /v1/system `usage`)."""
        q = self.quota(provider)
        if not q:
            return None
        return {"used": round(self.gpu_used(provider, now), 2), "unit": q["unit"], "per": q["per"],
                "limit": q.get("limit")}

    def _sharing(self, provider: str) -> list[str]:
        key = self.gpu_quota_key(provider)
        return [p for p in {provider, key, *limits()["gpu_quota"], *limits()["gpu_shares_quota"]}
                if self.gpu_quota_key(p) == key]

    def units_per_hour(self, provider: str, gpu_type: str | None) -> float:
        q = self.quota(provider) or {}
        if q.get("unit") == "hours" or "units_per_hour" not in q:
            return 1.0
        u = q["units_per_hour"]
        return float(u.get(gpu_type or "", u.get("default", 2.0)))

    def record_gpu(self, provider: str, hours: float, gpu_type: str | None, job_id: str | None = None,
                   note: str | None = None, ts: float | None = None, units: bool = True) -> None:
        """GPU time, in hours, and in the provider's quota unit when that is not hours (estimated
        from units_per_hour). units=False: the units are measured elsewhere (record_units)."""
        self.record("gpu", provider, hours, job_id, note, ts)
        q = self.quota(provider)
        if units and q and q.get("unit") != "hours":
            self.record("gpu_units", provider, hours * self.units_per_hour(provider, gpu_type), job_id, note, ts)

    def record_units(self, provider: str, units: float, job_id: str | None = None, note: str | None = None) -> None:
        """Quota units measured from the provider's own balance (Colab: before/after a run)."""
        self.record("gpu_units", provider, units, job_id, note)

    def gpu_hours(self, provider: str, period: str = "week", now: float | None = None) -> float:
        """Hours used on this provider's quota (providers sharing a quota count together)."""
        return sum(self.total("gpu", p, period, now) for p in self._sharing(provider))

    def gpu_used(self, provider: str, now: float | None = None) -> float:
        """Used in the quota's own unit and period."""
        q = self.quota(provider)
        if not q:
            return self.gpu_hours(provider, "month", now)
        kind = "gpu" if q.get("unit") == "hours" else "gpu_units"
        return sum(self.total(kind, p, q["per"], now) for p in self._sharing(provider))

    def gpu_left(self, provider: str, now: float | None = None) -> float | None:
        q = self.quota(provider)
        return None if not q or q.get("limit") is None else max(0.0, float(q["limit"]) - self.gpu_used(provider, now))

    def gpu_left_hours(self, provider: str, gpu_type: str | None = None, now: float | None = None) -> float | None:
        left = self.gpu_left(provider, now)
        return None if left is None else left / self.units_per_hour(provider, gpu_type)

    def quota_text(self, provider: str, now: float | None = None) -> str:
        q = self.quota(provider)
        if not q:
            return "no limit"
        if q.get("limit") is None:
            return f"{self.gpu_used(provider, now):.1f} {q['unit']} used this {q['per']}"
        return f"{self.gpu_used(provider, now):.1f} of {q['limit']} {q['unit']} used this {q['per']}"


def record_llm(provider: str, requests: int = 1, ok: bool = True, step: str | None = None) -> None:
    """Called by kodama_engine.llm for every request. Never raises: metering must not break a job."""
    try:
        m = Meter()
        m.record("llm", provider, requests, note=f"{step or ''}{'' if ok else ' (failed)'}".strip() or None)
        m.close()
    except Exception:  # noqa: BLE001
        pass

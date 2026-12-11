"""Speed up GPU setup (M7c, docs/API.md "env_cache"): an opt-in stored copy of the ready GPU environment.

Off by default, kept in <app-data>/gpu_cache.json.
  kaggle  the copy is the output of the run that built it (a private notebook); later runs attach that notebook as
          a kernel source (providers/remote.py KaggleGPU). No manual steps and no Kaggle key on the GPU.
  colab   not available yet: storing it on Google Drive needs Drive access without a browser OK on every new
          runtime, which needs Kodama's own Google sign-in (PRODUCT_SPEC §8, planned for v2). Measured in M7c:
          `colab drivemount` asks again on every new runtime, and the Colab CLI's sign-in cannot use the Drive API
          (its Google project has the Drive API switched off: 403 accessNotConfigured).
The GPU side is engine/colab/env_cache.py (archive, version key, fallback to the normal install).
"""

from __future__ import annotations

import json
import logging
import threading
import time
from datetime import datetime, timezone

from .appdata import app_dir

log = logging.getLogger("kodama_engine.gpu_cache")
LOCK = threading.Lock()
PROVIDERS = ("colab", "kaggle")
AVAILABLE = {"kaggle"}
NOT_AVAILABLE = {"colab": "Not available yet: keeping a copy on Google Drive needs Kodama's own Google sign-in "
                          "(planned for version 2)."}

_DEFAULT = {"on": False, "status": "off", "bytes": None, "saved_at": None, "message": None}
_busy: set[str] = set()


class BusyError(Exception):
    pass


class NotAvailable(Exception):
    pass


def _path():
    return app_dir() / "gpu_cache.json"


def _read() -> dict:
    p = _path()
    try:
        d = json.loads(p.read_text()) if p.exists() else {}
    except (OSError, json.JSONDecodeError):
        d = {}
    return d if isinstance(d, dict) else {}


def _write(d: dict) -> None:
    p = _path()
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".part")
    tmp.write_text(json.dumps(d, indent=1))
    tmp.replace(p)


def get(provider: str) -> dict:
    """Everything stored for one provider (incl. internal fields such as Kaggle's source notebook)."""
    if provider not in AVAILABLE:
        return {**_DEFAULT, "status": "unavailable", "message": NOT_AVAILABLE.get(provider)}
    with LOCK:
        return {**_DEFAULT, **(_read().get(provider) or {})}


def update(provider: str, **changes) -> dict:
    if provider not in AVAILABLE:
        return get(provider)
    with LOCK:
        d = _read()
        cur = {**_DEFAULT, **(d.get(provider) or {}), **changes}
        cur["on"] = cur["status"] == "on"
        d[provider] = cur
        _write(d)
        return cur


def enabled(provider: str) -> bool:
    return get(provider)["status"] == "on"


def public() -> dict:
    """The `env_cache` object of GET /v1/gpu/settings."""
    return {p: {"available": p in AVAILABLE, **{k: get(p).get(k) for k in ("on", "status", "bytes", "saved_at", "message")}}
            for p in PROVIDERS}


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def record_run(provider: str, st: dict | None, **extra) -> None:
    """What a GPU run reported (env_cache_state.json): a stored copy's size, or why it was not stored."""
    if not st or not enabled(provider):
        return
    s = st.get("state")
    if s == "saved":
        update(provider, bytes=st.get("bytes"), saved_at=now_iso(), message=None, **extra)
        log.info("%s: environment stored (%s bytes)", provider, st.get("bytes"))
    elif s == "skipped" and "space" in str(st.get("reason", "")):
        update(provider, message="The last run could not store the copy: not enough space for it.")
    elif s == "failed":
        update(provider, message="The last run could not store the copy; the next run tries again.")
    elif s == "restored":
        update(provider, message=None)


def set_on(provider: str, on: bool) -> dict:
    """PUT env_cache {provider: on}."""
    if provider not in PROVIDERS:
        raise ValueError(f"unknown provider {provider!r}")
    if provider not in AVAILABLE:
        if on:
            raise NotAvailable(provider)
        return get(provider)
    if provider in _busy:
        raise BusyError(provider)
    if not on:
        return update(provider, status="off", message=None)
    return get(provider) if get(provider)["status"] == "on" else update(provider, status="on", message=None)


def delete(provider: str, kaggle=None) -> dict:
    """Turn it off and remove the stored copy (Kaggle: the private notebook whose output holds it)."""
    if provider not in PROVIDERS:
        raise ValueError(f"unknown provider {provider!r}")
    if provider not in AVAILABLE:
        raise NotAvailable(provider)
    if provider in _busy:
        raise BusyError(provider)
    src = get(provider).get("source")
    update(provider, status="deleting", message=None)

    def work():
        try:
            if src and kaggle is not None:
                kaggle.delete_cache(src)
            update(provider, status="off", bytes=None, saved_at=None, source=None, key=None, message=None)
        except Exception:  # noqa: BLE001 - shown as a plain message
            log.exception("%s env cache delete", provider)
            update(provider, status="off", message="Could not delete the stored copy; delete the notebook on kaggle.com.")
        finally:
            _busy.discard(provider)

    _busy.add(provider)
    threading.Thread(target=work, daemon=True).start()
    return get(provider)


def wait_idle(provider: str, timeout: float = 5.0) -> None:
    """Tests: wait for a background delete."""
    end = time.time() + timeout
    while provider in _busy and time.time() < end:
        time.sleep(0.02)

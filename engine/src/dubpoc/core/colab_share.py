"""One Colab session shared by this app's jobs (M6b, docs/API.md "gpu_fallback").

Colab gives an account one GPU runtime at a time. A job that wants Colab while another job of this app holds the
session waits for it (no fallback to another provider: Colab can run, it is only busy), and a finishing run hands
its session to the next waiting Colab job ("warm" session: setup already done) instead of closing it.
"""

from __future__ import annotations

import json
import threading
import time

from .appdata import app_dir
from .states import State as S

LOCK = threading.Lock()
WAIT_S = 10.0  # how often a waiting job looks again
WARM_MAX_S = 600.0  # a handed-over session nobody took within this is closed
CLAIM_MAX_S = 900.0  # a claim whose job died is ignored after this
MOVE_AFTER_S = 900.0  # Kaggle queue: offer "Move to Colab" after this


def _open(j) -> bool:
    r = j.progress.get("remote") or {}
    return r.get("provider") == "colab" and not r.get("closed")


def holder(store, me: str):
    """Another job of this app that holds (or is taking) the Colab session, or None."""
    now = time.time()
    for j in store.list({S.WAITING_GPU, S.DUBBING}):
        if j.id == me:
            continue
        if _open(j) or now - float(j.progress.get("colab_claim") or 0) < CLAIM_MAX_S:
            return j
    return None


def waiting(store, me: str) -> list:
    """Other jobs waiting for Colab (no session of their own yet)."""
    return [j for j in store.list({S.WAITING_GPU}) if j.id != me and j.gpu_provider == "colab" and not _open(j)]


def _warm_path():
    return app_dir() / "colab_warm.json"


def put_warm(session: str, gpu: str | None) -> None:
    p = _warm_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps({"session": session, "gpu": gpu, "at": time.time()}))


def take_warm(gpu: str | None) -> tuple[str | None, str | None]:
    """(a session to reuse, a stale session to close). Removes the record."""
    p = _warm_path()
    if not p.exists():
        return None, None
    try:
        w = json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        p.unlink(missing_ok=True)
        return None, None
    p.unlink(missing_ok=True)
    fresh = time.time() - float(w.get("at") or 0) < WARM_MAX_S
    if fresh and (gpu is None or w.get("gpu") in (None, gpu)):
        return w["session"], None
    return None, w.get("session")


def stale_warm() -> str | None:
    """A handed-over session nobody took in time: the caller closes it (it would keep using units)."""
    p = _warm_path()
    if not p.exists():
        return None
    with LOCK:
        try:
            w = json.loads(p.read_text())
        except (OSError, json.JSONDecodeError):
            w = {}
        if time.time() - float(w.get("at") or 0) < WARM_MAX_S:
            return None
        p.unlink(missing_ok=True)
        return w.get("session")


def move_offer(j, colab_ready: bool, store) -> str | None:
    """"colab" when a job has waited in the Kaggle queue long enough and Colab is free."""
    r = j.progress.get("remote") or {}
    if j.state != S.WAITING_GPU or j.gpu_provider != "kaggle" or r.get("provider") != "kaggle" or r.get("closed"):
        return None
    if r.get("remote_state") not in (None, "", "queued", "starting") or time.time() - float(r.get("started") or time.time()) < MOVE_AFTER_S:
        return None
    if not colab_ready or holder(store, j.id):
        return None
    return "colab"

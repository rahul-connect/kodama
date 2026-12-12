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
PING_MAX_S = 60.0  # a waiting job whose runner has not looked for this long does not hold up the line
PARALLEL_AFTER_S = 1800.0  # expected Colab wait above this: Kaggle runs the job at the same time (kaggle_parallel)
SHORT_VIDEO_S = 300.0  # a clip shorter than this always waits for Colab (Kaggle's own setup + queue would cost more)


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


def put_warm(session: str, gpu: str | None, keep_s: float = WARM_MAX_S, state: str = "ready") -> None:
    """A set-up session for the next Colab job: handed over (WARM_MAX_S), kept after a job (keep_after_min) or
    being set up by a warm-up (state "warming")."""
    p = _warm_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    now = time.time()
    p.write_text(json.dumps({"session": session, "gpu": gpu, "at": now, "until": now + keep_s, "state": state}))


def _warm() -> dict | None:
    p = _warm_path()
    if not p.exists():
        return None
    try:
        return json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        p.unlink(missing_ok=True)
        return None


def _until(w: dict) -> float:
    return float(w.get("until") or float(w.get("at") or 0) + WARM_MAX_S)


def warming() -> bool:
    """A warm-up is setting a session up right now: a Colab job waits for it instead of opening its own."""
    w = _warm()
    return bool(w and w.get("state") == "warming" and time.time() < _until(w))


def warm_state() -> str | None:
    """"warming" | "ready" | None."""
    w = _warm()
    return w.get("state", "ready") if w and time.time() < _until(w) else None


def take_warm(gpu: str | None) -> tuple[str | None, str | None]:
    """(a session to reuse, a stale session to close). Removes the record."""
    p = _warm_path()
    w = _warm()
    if w is None or w.get("state") == "warming":
        return None, None
    p.unlink(missing_ok=True)
    fresh = time.time() < _until(w)
    if fresh and (gpu is None or w.get("gpu") in (None, gpu)):
        return w["session"], None
    return None, w.get("session")


def drop_warm(session: str) -> None:
    w = _warm()
    if w and w.get("session") == session:
        _warm_path().unlink(missing_ok=True)


def stale_warm() -> str | None:
    """A kept / handed-over session nobody took in time: the caller closes it (it would keep using units)."""
    with LOCK:
        w = _warm()
        if not w or time.time() < _until(w):
            return None
        _warm_path().unlink(missing_ok=True)
        return w.get("session")


# ------------------------------------------------------------------ GPU settings (docs/API.md "GPU settings")
SETTINGS_DEFAULT = {"keep_after_min": 0, "warmup_on_fix": False, "colab_plan": None}
# v1.0.3: the user's Colab plan → the monthly compute units (None: Free has no fixed monthly total). Not chosen
# yet (colab_plan None): limits.json's value, as before.
COLAB_PLANS = {"free": None, "pro": 100, "pro_plus": 500}


def _settings_path():
    return app_dir() / "gpu_settings.json"


def settings() -> dict:
    p = _settings_path()
    try:
        d = json.loads(p.read_text()) if p.exists() else {}
    except (OSError, json.JSONDecodeError):
        d = {}
    return {k: d.get(k, v) for k, v in SETTINGS_DEFAULT.items()}


def save_settings(changes: dict) -> dict:
    cur = settings()
    if "keep_after_min" in changes:
        v = changes["keep_after_min"]
        if v not in (0, 10) or isinstance(v, bool):
            raise ValueError("keep_after_min must be 0 or 10")
        cur["keep_after_min"] = v
    if "warmup_on_fix" in changes:
        if not isinstance(changes["warmup_on_fix"], bool):
            raise ValueError("warmup_on_fix must be true or false")
        cur["warmup_on_fix"] = changes["warmup_on_fix"]
    if "colab_plan" in changes:
        if changes["colab_plan"] not in COLAB_PLANS:
            raise ValueError("colab_plan must be free, pro or pro_plus")
        cur["colab_plan"] = changes["colab_plan"]
    p = _settings_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(cur))
    return cur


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


# ------------------------------------------------------------------ the line (M6c): who runs next, how long to wait
def ordinal(n: int) -> str:
    return f"{n}{'th' if 10 <= n % 100 <= 20 else {1: 'st', 2: 'nd', 3: 'rd'}.get(n % 10, 'th')}"


def line(store) -> tuple[list, list]:
    """(jobs holding or taking the session, jobs waiting for it in run order: first come, first served)."""
    now = time.time()
    hold, wait = [], []
    for j in store.list({S.WAITING_GPU, S.DUBBING}):
        if j.gpu_provider != "colab":
            continue
        if _open(j) or now - float(j.progress.get("colab_claim") or 0) < CLAIM_MAX_S:
            hold.append(j)
        elif j.state == S.WAITING_GPU:
            wait.append(j)
    wait.sort(key=lambda j: (float(j.progress.get("colab_since") or 9e18), j.created_at))
    return hold, wait


def first_waiting(store) -> str | None:
    """The waiting job that gets the session next (one whose runner is alive: it looked within PING_MAX_S)."""
    now = time.time()
    _, wait = line(store)
    return next((j.id for j in wait if now - float(j.progress.get("colab_ping") or 0) < PING_MAX_S), None)


def expected_wait(store, me: str, gpu_s, remaining_s) -> float | None:
    """Seconds until `me` gets the session: what the holder still needs on the GPU plus the GPU time of every job
    ahead of it (on a handed-over session: no setup). `gpu_s(job)` / `remaining_s(job)`: seconds or None."""
    hold, wait = line(store)
    total = 0.0
    for h in hold:
        r = remaining_s(h)
        if r is None:
            return None
        total += r
    for j in wait:
        if j.id == me:
            return total
        g = gpu_s(j)
        if g is None:
            return None
        total += g
    return None


def place(store, j) -> dict | None:
    """docs/API.md job.queue (without wait_s)."""
    if j.state != S.WAITING_GPU or j.gpu_provider != "colab" or _open(j):
        return None
    hold, wait = line(store)
    ids = [w.id for w in wait]
    if j.id not in ids:
        return None
    n = ids.index(j.id) + 1
    if not hold and n == 1:
        return None  # nobody ahead: it is starting
    return {"provider": "colab", "place": n, "label": "Next on Colab" if n == 1 else f"{ordinal(n)} in queue"}


def kaggle_busy(store, me: str) -> bool:
    return any(j.id != me and j.gpu_provider == "kaggle" for j in store.list({S.WAITING_GPU, S.DUBBING}))


def go_parallel(j, wait_s: float | None, kaggle_ready: bool, store) -> bool:
    """kaggle_parallel: run on Kaggle now instead of waiting long for the shared Colab session."""
    o = j.options
    return (o.get("kaggle_parallel", True) and "kaggle" in (o.get("gpu_fallback") or [])
            and float(o.get("duration") or 0) >= SHORT_VIDEO_S and wait_s is not None and wait_s > PARALLEL_AFTER_S
            and kaggle_ready and not kaggle_busy(store, j.id))

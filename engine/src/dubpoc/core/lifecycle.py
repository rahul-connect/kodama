"""M8c: app lifecycle and resilience — no lost work, smart pause / resume.

What the engine watches while it runs (`server.Engine.lifecycle_tick`, every few seconds):
- keep-awake: while a job works, idle system sleep is prevented (macOS `caffeinate -i`, Windows
  `SetThreadExecutionState`); closing the lid still sleeps. Released when nothing works.
- wake: a jump of the wall clock against the monotonic clock = the computer slept; remote runs are re-attached
  (their results collected, the next part goes on).
- internet: a job whose network step failed while offline waits ("Waiting for internet…", `resume_reason:
  internet`) and goes on by itself when the internet is back; local steps never wait for it. A remote run being
  watched is not counted as lost while this computer is offline.
- disk: a job pauses before the disk runs out (`resume_reason: disk`) and goes on when there is room again.
- battery (setting, off): below 20 % and not charging → local work pauses (`battery`), goes on when charging.
- start: jobs stopped by a crash / power loss / forced restart are continued (setting "Resume automatically on
  start", on) or shown paused; orphaned remote runs are collected or stopped (`Engine.orphans`).

Every probe is a module-level function the tests replace (`ONLINE`, `DISK_FREE`, `BATTERY`, `AWAKE`).
"""
from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Callable

from .appdata import app_dir

DEFAULTS = {"resume_on_start": True, "battery_pause": False}
BATTERY_MIN = 20  # percent
BATTERY_AGAIN = 25  # a paused job goes on above this (or when charging)
DISK_MIN_GB = 2.0  # below this a job pauses (a dub needs ~3 GB to start: runner.MIN_FREE_GB)
DISK_MARGIN_GB = 2.0  # a paused job goes on only with this much more than the limit: no pausing / resuming back and forth
DISK_AGAIN_GB = DISK_MIN_GB + DISK_MARGIN_GB
RESTART_MAX_AGE_S = 3 * 86400  # a job stopped by a crash longer ago than this is not continued by itself
WAKE_JUMP_S = 60.0  # the wall clock ran this much further than the monotonic clock: the computer slept

# why a job waits; the app shows the words (docs/API.md `resume_reason`)
WORDS = {
    "internet": ("Waiting for internet…", "It continues by itself when the connection is back."),
    "disk": ("Paused: the disk is almost full.", "Free up space; it continues by itself when there is room."),
    "battery": ("Paused: the battery is low.", "It continues by itself when the computer is charging."),
    "restart": ("Paused: Kodama was stopped while this job was working.", "Press Resume to continue from that step."),
}


def disk_need_gb(free: float | None) -> int:
    """How much more free space a paused job needs to go on (whole GB, at least 1)."""
    import math  # noqa: PLC0415

    return max(1, math.ceil(DISK_AGAIN_GB - (free or 0.0)))


def disk_words(need: int) -> str:
    return f"Paused: needs about {need} GB more free space."


# ---------------------------------------------------------------------- settings
def _path() -> Path:
    return app_dir() / "lifecycle.json"


def settings() -> dict:
    try:
        d = json.loads(_path().read_text())
    except (OSError, ValueError):
        d = {}
    return {k: bool(d.get(k, v)) for k, v in DEFAULTS.items()}


def save_settings(changes: dict) -> dict:
    s = settings()
    for k in DEFAULTS:
        if k in changes:
            if not isinstance(changes[k], bool):
                raise ValueError(f"{k} must be true or false")
            s[k] = changes[k]
    _path().write_text(json.dumps(s, indent=1))
    return s


# ---------------------------------------------------------------------- probes (replaceable)
HOSTS = (("colab.research.google.com", 443), ("www.kaggle.com", 443), ("1.1.1.1", 443))


def _online() -> bool:
    for host, port in HOSTS:
        try:
            socket.create_connection((host, port), timeout=3).close()
            return True
        except OSError:
            continue
    return False


ONLINE: Callable[[], bool] = _online
_last: tuple[float, bool] = (0.0, True)


def online(max_age_s: float = 10.0) -> bool:
    """Is the internet reachable? Cached for a few seconds (the runner asks after every failure)."""
    global _last
    if time.monotonic() - _last[0] > max_age_s:
        _last = (time.monotonic(), bool(ONLINE()))
    return _last[1]


def forget_online() -> None:
    global _last
    _last = (0.0, True)


def _disk_free(p: Path) -> int:
    while not p.exists() and p != p.parent:
        p = p.parent
    return shutil.disk_usage(p).free


DISK_FREE: Callable[[Path], int] = _disk_free


def disk_free_gb(*paths: Path | None) -> float | None:
    """The least free space of the given folders (the work folder, the output folder), in GB."""
    free = []
    for p in paths:
        if p is None:
            continue
        try:
            free.append(DISK_FREE(Path(p)) / 1e9)
        except OSError:
            continue
    return min(free) if free else None


def _battery() -> dict | None:
    """{"percent": int, "charging": bool} or None (no battery / unknown)."""
    try:
        if sys.platform == "darwin":
            out = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True, timeout=5).stdout
            import re  # noqa: PLC0415

            m = re.search(r"(\d+)%;\s*([^;]+);", out)
            if not m or "InternalBattery" not in out:
                return None
            state = m[2].strip().lower()
            return {"percent": int(m[1]), "charging": state in ("charging", "charged", "finishing charge")
                    or "ac power" in out.lower().splitlines()[0]}
        if os.name == "nt":
            import ctypes  # noqa: PLC0415

            class SPS(ctypes.Structure):
                _fields_ = [("ACLineStatus", ctypes.c_byte), ("BatteryFlag", ctypes.c_byte),
                            ("BatteryLifePercent", ctypes.c_byte), ("SystemStatusFlag", ctypes.c_byte),
                            ("BatteryLifeTime", ctypes.c_ulong), ("BatteryFullLifeTime", ctypes.c_ulong)]

            s = SPS()
            if not ctypes.windll.kernel32.GetSystemPowerStatus(ctypes.byref(s)):
                return None
            pct = s.BatteryLifePercent & 0xFF
            if s.BatteryFlag & 128 or pct == 255:  # no system battery
                return None
            return {"percent": pct, "charging": s.ACLineStatus == 1}
    except Exception:  # noqa: BLE001 - unknown = never pause for it
        return None
    return None


BATTERY: Callable[[], dict | None] = _battery


def battery_low(b: dict | None) -> bool:
    return bool(b) and not b["charging"] and b["percent"] < BATTERY_MIN


def battery_ok(b: dict | None) -> bool:
    return not b or b["charging"] or b["percent"] >= BATTERY_AGAIN


# ---------------------------------------------------------------------- keep-awake
class Awake:
    """Prevents idle system sleep while held (lid-close / user sleep still work)."""

    def __init__(self):
        self.held = False
        self._p: subprocess.Popen | None = None
        self._t: threading.Thread | None = None
        self._stop = threading.Event()

    def hold(self) -> None:
        if self.held:
            return
        self.held = True
        if sys.platform == "darwin":  # -i: no idle sleep; -w: ends with this engine even if it crashes
            try:
                self._p = subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            except OSError:
                self._p = None
        elif os.name == "nt":  # the state belongs to the thread that set it: a thread that waits
            self._stop.clear()

            def keep() -> None:
                import ctypes  # noqa: PLC0415

                k = ctypes.windll.kernel32
                k.SetThreadExecutionState(0x80000000 | 0x00000001)  # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
                self._stop.wait()
                k.SetThreadExecutionState(0x80000000)

            self._t = threading.Thread(target=keep, name="keep-awake", daemon=True)
            self._t.start()

    def release(self) -> None:
        if not self.held:
            return
        self.held = False
        if self._p is not None:
            self._p.terminate()
            self._p = None
        self._stop.set()
        self._t = None


AWAKE: Callable[[], Awake] = Awake


class WakeClock:
    """Notices that the computer slept: the wall clock jumps, the monotonic clock (paused in sleep) does not."""

    def __init__(self):
        self.wall, self.mono = time.time(), time.monotonic()

    def slept(self, expected_s: float = 0.0) -> float:
        """Seconds asleep since the last call (0 if none). Also when the monotonic clock counts sleep (Windows):
        then the wall time between two ticks is far longer than the tick interval."""
        wall, mono = time.time(), time.monotonic()
        gap = max((wall - self.wall) - (mono - self.mono), (wall - self.wall) - expected_s if expected_s else 0.0)
        self.wall, self.mono = wall, mono
        return gap if gap > WAKE_JUMP_S else 0.0

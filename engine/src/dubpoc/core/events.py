"""In-process event stream: progress, warnings, errors and state changes of jobs.

M3 sends these over WS /v1/events unchanged (docs/API.md). Subscribers are plain callables;
a subscriber that raises is dropped from that event, never the publisher. The last events
are kept so a late subscriber (or `job status`) can catch up.
"""

from __future__ import annotations

import threading
import time
from collections import deque
from dataclasses import asdict, dataclass, field
from typing import Any, Callable


@dataclass
class ErrorInfo:
    """Every error the user sees: what happened and what to do (PRODUCT_SPEC §1.3)."""
    code: str
    message: str
    action: str

    def to_dict(self) -> dict:
        return asdict(self)


@dataclass
class Event:
    type: str  # progress | warning | error | state | finished
    job: str | None
    data: dict[str, Any] = field(default_factory=dict)
    ts: float = field(default_factory=time.time)

    def to_dict(self) -> dict:
        return {"type": self.type, "job": self.job, "ts": round(self.ts, 3), **self.data}


Subscriber = Callable[[Event], None]


class EventBus:
    def __init__(self, keep: int = 500):
        self._subs: list[Subscriber] = []
        self._lock = threading.Lock()
        self.history: deque[Event] = deque(maxlen=keep)

    def subscribe(self, fn: Subscriber) -> Callable[[], None]:
        with self._lock:
            self._subs.append(fn)
        return lambda: self.unsubscribe(fn)

    def unsubscribe(self, fn: Subscriber) -> None:
        with self._lock:
            if fn in self._subs:
                self._subs.remove(fn)

    def publish(self, ev: Event) -> Event:
        with self._lock:
            self.history.append(ev)
            subs = list(self._subs)
        for fn in subs:
            try:
                fn(ev)
            except Exception:  # noqa: BLE001 - a broken listener must not stop the job
                pass
        return ev

    # helpers with the shapes from docs/API.md
    def progress(self, job: str, stage: str, chunk: int | None = None, chunks: int | None = None,
                 eta_s: float | None = None, message: str | None = None) -> Event:
        d = {"stage": stage, "chunk": chunk, "chunks": chunks, "eta_s": None if eta_s is None else round(eta_s)}
        if message:
            d["message"] = message
        return self.publish(Event("progress", job, d))

    def warning(self, job: str | None, code: str, message: str, details: str | None = None) -> Event:
        return self.publish(Event("warning", job, {"code": code, "message": message,
                                                   **({"details": details} if details else {})}))

    def error(self, job: str | None, err: ErrorInfo) -> Event:
        return self.publish(Event("error", job, {"error": err.to_dict()}))

    def state(self, job: str, state: str, previous: str | None = None, **extra) -> Event:
        return self.publish(Event("state", job, {"state": state, "previous": previous, **extra}))

    def finished(self, job: str, output: str | None, partial: bool = False) -> Event:
        return self.publish(Event("finished", job, {"output": output, "partial": partial}))


BUS = EventBus()  # the process-wide bus

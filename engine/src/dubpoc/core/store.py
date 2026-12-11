"""Local SQLite job store (one file in the app-data folder; survives restarts).

Tables: jobs (one row per job), history (every state change), events (what the event bus
published, so another process, `job status` or later the API, can read it) and usage
(the usage meter: LLM requests and GPU hours per provider).
Every state change goes through `transition`, which allows only the moves in states.py.
"""

from __future__ import annotations

import json
import os
import secrets
import sys
import sqlite3
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator

from .appdata import db_path
from .events import BUS, ErrorInfo, Event, EventBus
from .states import FINAL, LOCAL_WORK, InvalidTransition, State, can

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    file TEXT NOT NULL,
    clip_id TEXT,
    output_dir TEXT,
    options TEXT NOT NULL DEFAULT '{}',
    state TEXT NOT NULL,
    resume_state TEXT,
    progress TEXT NOT NULL DEFAULT '{}',
    error TEXT,
    output TEXT,
    gpu_provider TEXT NOT NULL DEFAULT 'manual',
    owner_pid INTEGER,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS history (
    job_id TEXT NOT NULL, ts REAL NOT NULL, from_state TEXT, to_state TEXT NOT NULL, note TEXT
);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, job_id TEXT, ts REAL NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS usage (
    id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, day TEXT NOT NULL, kind TEXT NOT NULL,
    provider TEXT NOT NULL, amount REAL NOT NULL, job_id TEXT, note TEXT
);
CREATE TABLE IF NOT EXISTS review (
    job_id TEXT PRIMARY KEY, data TEXT NOT NULL, updated_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS drafts (
    pos INTEGER NOT NULL, file TEXT PRIMARY KEY, choices TEXT NOT NULL, updated_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS usage_by_day ON usage (kind, provider, day);
CREATE INDEX IF NOT EXISTS events_by_job ON events (job_id, id);
"""


@dataclass
class Job:
    id: str
    file: str
    state: State
    options: dict[str, Any] = field(default_factory=dict)
    clip_id: str | None = None
    output_dir: str | None = None
    resume_state: State | None = None
    progress: dict[str, Any] = field(default_factory=dict)
    error: dict[str, Any] | None = None
    output: str | None = None
    gpu_provider: str = "manual"
    owner_pid: int | None = None
    created_at: float = 0.0
    updated_at: float = 0.0

    def to_dict(self) -> dict:
        """The job object of docs/API.md."""
        return {"id": self.id, "state": self.state.value, "file": self.file, "clip_id": self.clip_id,
                "options": self.options, "progress": self.progress, "error": self.error, "output": self.output,
                "output_dir": self.output_dir, "gpu_provider": self.gpu_provider,
                "resume_state": self.resume_state.value if self.resume_state else None,
                "created_at": _iso(self.created_at), "updated_at": _iso(self.updated_at)}


def _iso(t: float) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def _alive(pid: int | None) -> bool:
    if not pid:
        return False
    if sys.platform == "win32":  # os.kill(pid, 0) would send Ctrl-C there (signal 0 is CTRL_C_EVENT)
        import ctypes  # noqa: PLC0415

        k = ctypes.windll.kernel32
        h = k.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            return False
        code = ctypes.c_ulong()
        ok = k.GetExitCodeProcess(h, ctypes.byref(code))
        k.CloseHandle(h)
        return bool(ok) and code.value == 259  # STILL_ACTIVE
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


WAIT_KEYS = ("resume_reason", "resume_at", "notice", "llm_choice", "disk_need_gb")


def wait_over(progress: dict, src: State, to: State) -> dict:
    """The progress after a state change: a pause / wait (`resume_reason`) that ends drops its words and reason, so
    no warning outlives the state it describes; "Reusing saved work…" lasts only for the move that started it."""
    out = progress
    if src in (State.PAUSED, State.PARTIAL) and to != src and progress.get("resume_reason"):
        out = {k: v for k, v in progress.items() if k not in WAIT_KEYS}
    if src != State.FAILED and (out.get("activity") or {}).get("kind") == "reusing":
        out = {k: v for k, v in out.items() if k != "activity"}
    return out


class Store:
    def __init__(self, path: Path | None = None, bus: EventBus | None = None, persist_events: bool = True):
        self.path = Path(path or db_path())
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.bus = bus or BUS
        self.db = sqlite3.connect(self.path, timeout=30, isolation_level=None)  # autocommit; explicit BEGINs
        self._owner = threading.get_ident()
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript(SCHEMA)
        self._local = threading.local()  # events can be published from job threads: one connection each
        self._unsub = self.bus.subscribe(self._save_event) if persist_events else None

    def close(self) -> None:
        if self._unsub:
            self._unsub()
        self.db.close()

    @contextmanager
    def tx(self) -> Iterator[sqlite3.Connection]:
        self.db.execute("BEGIN IMMEDIATE")  # one writer at a time, also across processes
        try:
            yield self.db
            self.db.execute("COMMIT")
        except BaseException:
            self.db.execute("ROLLBACK")
            raise

    # ------------------------------------------------------------------ jobs
    def create(self, file: str, options: dict | None = None, output_dir: str | None = None,
               gpu_provider: str = "manual", clip_id: str | None = None) -> Job:
        now = time.time()
        jid = "j_" + secrets.token_hex(3)
        with self.tx() as db:
            db.execute("INSERT INTO jobs (id, file, clip_id, output_dir, options, state, gpu_provider, created_at, updated_at)"
                       " VALUES (?,?,?,?,?,?,?,?,?)",
                       (jid, file, clip_id, output_dir, json.dumps(options or {}), State.QUEUED.value, gpu_provider, now, now))
            db.execute("INSERT INTO history VALUES (?,?,?,?,?)", (jid, now, None, State.QUEUED.value, "created"))
        self.bus.state(jid, State.QUEUED.value, None)
        return self.get(jid)

    def _row(self, r: sqlite3.Row) -> Job:
        return Job(id=r["id"], file=r["file"], state=State(r["state"]), options=json.loads(r["options"]),
                   clip_id=r["clip_id"], output_dir=r["output_dir"],
                   resume_state=State(r["resume_state"]) if r["resume_state"] else None,
                   progress=json.loads(r["progress"]), error=json.loads(r["error"]) if r["error"] else None,
                   output=r["output"], gpu_provider=r["gpu_provider"], owner_pid=r["owner_pid"], created_at=r["created_at"], updated_at=r["updated_at"])

    def get(self, job_id: str) -> Job:
        r = self.db.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
        if r is None:
            raise KeyError(f"no job {job_id!r}")
        return self._row(r)

    def find(self, prefix: str) -> Job:
        """A job by id or unambiguous id prefix (for the CLI)."""
        rows = self.db.execute("SELECT * FROM jobs WHERE id LIKE ?", (prefix + "%",)).fetchall()
        if len(rows) != 1:
            raise KeyError(f"no job {prefix!r}" if not rows else f"{prefix!r} matches {len(rows)} jobs")
        return self._row(rows[0])

    def list(self, states: set[State] | None = None) -> list[Job]:
        jobs = [self._row(r) for r in self.db.execute("SELECT * FROM jobs ORDER BY created_at").fetchall()]
        return [j for j in jobs if not states or j.state in states]

    _FIELDS = {"clip_id", "output_dir", "options", "progress", "error", "output", "gpu_provider", "owner_pid"}

    def update(self, job_id: str, **fields) -> Job:
        """Change fields other than the state."""
        bad = set(fields) - self._FIELDS
        if bad:
            raise ValueError(f"not updatable here: {sorted(bad)}")
        sets = {k: json.dumps(v) if k in ("options", "progress", "error") and v is not None else v for k, v in fields.items()}
        with self.tx() as db:
            db.execute(f"UPDATE jobs SET {', '.join(f'{k} = ?' for k in sets)}, updated_at = ? WHERE id = ?",
                       (*sets.values(), time.time(), job_id))
        return self.get(job_id)

    def transition(self, job_id: str, to: State, note: str | None = None, error: ErrorInfo | None = None,
                   expect: State | None = None, **fields) -> Job:
        """Move a job to another state, if that move is allowed. Raises InvalidTransition.
        `expect`: only if the job is still in that state (someone may have paused or cancelled it)."""
        with self.tx() as db:
            r = db.execute("SELECT state, resume_state, progress FROM jobs WHERE id = ?", (job_id,)).fetchone()
            if r is None:
                raise KeyError(f"no job {job_id!r}")
            src = State(r["state"])
            if src == to and (expect is None or expect == src):
                same = True  # e.g. paused -> paused (pause twice, the engine stopping a paused job): nothing moves
            elif not can(src, to) or (expect is not None and src != expect):
                raise InvalidTransition(job_id, src, to)
            else:
                same = False
            sets: dict[str, Any] = {"updated_at": time.time()}
            if not same:
                sets["state"] = to.value
                sets["resume_state"] = src.value if to == State.PAUSED else None
                if "progress" not in fields:  # a wait that ends takes its words with it (card, review, menu bar)
                    old = json.loads(r["progress"] or "{}")
                    new = wait_over(old, src, to)
                    if new is not old:
                        sets["progress"] = json.dumps(new)
            if error is not None:
                sets["error"] = json.dumps(error.to_dict())
            elif to not in (State.FAILED, State.PAUSED):
                sets["error"] = None
            for k, v in fields.items():
                if k not in self._FIELDS:
                    raise ValueError(f"not updatable here: {k}")
                sets[k] = json.dumps(v) if k in ("options", "progress", "error") and v is not None else v
            db.execute(f"UPDATE jobs SET {', '.join(f'{k} = ?' for k in sets)} WHERE id = ?", (*sets.values(), job_id))
            if not same:
                db.execute("INSERT INTO history VALUES (?,?,?,?,?)", (job_id, time.time(), src.value, to.value, note))
        if same:
            return self.get(job_id)
        self.bus.state(job_id, to.value, src.value, **({"note": note} if note else {}))
        if error is not None:
            self.bus.error(job_id, error)
        return self.get(job_id)

    def pause(self, job_id: str) -> Job:
        return self.transition(job_id, State.PAUSED, "paused")

    def resume(self, job_id: str) -> Job:
        j = self.get(job_id)
        if j.state != State.PAUSED or j.resume_state is None:
            raise InvalidTransition(job_id, j.state, j.resume_state or State.QUEUED)
        return self.transition(job_id, j.resume_state, "resumed")

    def cancel(self, job_id: str) -> Job:
        return self.transition(job_id, State.FAILED, "cancelled",
                               error=ErrorInfo("cancelled", "You cancelled this job.",
                                               "Start it again (Start, or `uv run job start <id>`); finished steps are reused."))

    def delete(self, job_id: str) -> None:
        """Forget a job: its row, history and events. Its files (the dubbed video, caches) stay."""
        with self.tx() as db:
            for table, col in (("events", "job_id"), ("history", "job_id"), ("review", "job_id"), ("jobs", "id")):
                db.execute(f"DELETE FROM {table} WHERE {col} = ?", (job_id,))

    # ------------------------------------------------------------------ Watch & review work
    def review(self, job_id: str) -> dict:
        """The saved Watch & review work of a job (fixes waiting, marks, drafts…; docs/API.md); {} when none."""
        r = self.db.execute("SELECT data FROM review WHERE job_id = ?", (job_id,)).fetchone()
        return json.loads(r["data"]) if r else {}

    def put_review(self, job_id: str, data: dict) -> None:
        with self.tx() as db:
            if data:
                db.execute("INSERT INTO review (job_id, data, updated_at) VALUES (?, ?, ?) ON CONFLICT(job_id) "
                           "DO UPDATE SET data = excluded.data, updated_at = excluded.updated_at",
                           (job_id, json.dumps(data, ensure_ascii=False), time.time()))
            else:
                db.execute("DELETE FROM review WHERE job_id = ?", (job_id,))

    # ------------------------------------------------------------------ the add-videos list (docs/API.md drafts)
    def drafts(self) -> list[dict]:
        """The videos added but not dubbed yet, in order, with the app's choices for each."""
        return [{"file": r["file"], "choices": json.loads(r["choices"])}
                for r in self.db.execute("SELECT file, choices FROM drafts ORDER BY pos")]

    def put_drafts(self, drafts: list[dict]) -> None:
        """Replace the whole list (a file listed twice keeps its first place)."""
        now, seen = time.time(), set()
        with self.tx() as db:
            db.execute("DELETE FROM drafts")
            for d in drafts:
                if d["file"] in seen:
                    continue
                seen.add(d["file"])
                db.execute("INSERT INTO drafts (pos, file, choices, updated_at) VALUES (?, ?, ?, ?)",
                           (len(seen), d["file"], json.dumps(d.get("choices") or {}, ensure_ascii=False), now))

    def history(self, job_id: str) -> list[dict]:
        return [dict(r) for r in self.db.execute("SELECT * FROM history WHERE job_id = ? ORDER BY ts, rowid", (job_id,))]

    def recover_stale(self) -> list[Job]:
        """Jobs this machine was working on when the engine stopped (crash, sleep, quit):
        paused, so `resume` continues them from the step they were in."""
        out = []
        for j in self.list(LOCAL_WORK):
            if not _alive(j.owner_pid):
                j = self.transition(j.id, State.PAUSED, "interrupted (engine stopped)", owner_pid=None)
                self.bus.warning(j.id, "interrupted", f"The engine stopped while this job was {j.resume_state.value}. "
                                 "Resume it to continue from that step.")
                out.append(j)
        return out

    def unfinished(self) -> list[Job]:
        return [j for j in self.list() if j.state not in FINAL]

    # ------------------------------------------------------------------ events
    def _event_db(self) -> sqlite3.Connection:
        if threading.get_ident() == self._owner:
            return self.db
        c = getattr(self._local, "db", None)
        if c is None:
            c = self._local.db = sqlite3.connect(self.path, timeout=30, isolation_level=None)
        return c

    def _save_event(self, ev: Event) -> None:
        d = ev.to_dict()
        self._event_db().execute("INSERT INTO events (job_id, ts, type, data) VALUES (?,?,?,?)",
                        (ev.job, ev.ts, ev.type, json.dumps({k: v for k, v in d.items() if k not in ("type", "job", "ts")})))

    def events(self, job_id: str | None = None, limit: int = 50) -> list[dict]:
        q = "SELECT * FROM events" + (" WHERE job_id = ?" if job_id else "") + " ORDER BY id DESC LIMIT ?"
        rows = self.db.execute(q, ((job_id,) if job_id else ()) + (limit,)).fetchall()
        return [{"type": r["type"], "job": r["job_id"], "ts": r["ts"], **json.loads(r["data"])} for r in reversed(rows)]

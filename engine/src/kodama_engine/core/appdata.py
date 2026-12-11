"""The user's app-data folder, where the job store and the usage meter live.

macOS   ~/Library/Application Support/Kodama/
Windows %APPDATA%\\Kodama\\
Linux   $XDG_DATA_HOME/Kodama/ (default ~/.local/share/Kodama/)
$KODAMA_HOME overrides all of them (tests, portable installs).
"""

from __future__ import annotations

import os
import sqlite3
import sys
from pathlib import Path

APP = "Kodama"


def _base() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support"
    if sys.platform == "win32":
        return Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming")
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share")


class RealDataInTest(RuntimeError):
    """A test reached the user's real app-data folder (jobs.db, voices, quotas): never allowed."""


def app_dir() -> Path:
    if os.environ.get("KODAMA_HOME"):
        d = Path(os.environ["KODAMA_HOME"])
    elif os.environ.get("PYTEST_CURRENT_TEST") or os.environ.get("KODAMA_TESTING"):
        # Guard (M8b leak): tests always run in a temporary app-data folder (tests/conftest.py sets KODAMA_HOME for
        # every test, and step subprocesses inherit it). Without it a test would write into the user's Library.
        raise RealDataInTest("a test tried to use the real app-data folder; set KODAMA_HOME to a temporary folder")
    else:
        d = _base() / APP
    d.mkdir(parents=True, exist_ok=True)
    return d


def db_path() -> Path:
    return app_dir() / "jobs.db"


def connect(path: Path | str) -> sqlite3.Connection:
    """A connection to jobs.db that survives a crash or a power cut in the middle of a write.

    WAL: a commit is appended to jobs.db-wal and only becomes visible once its last frame (checksummed) is there, so a
    write cut halfway is simply not there after the restart; jobs.db itself changes only at a checkpoint, which can
    be repeated. synchronous=FULL: every commit is flushed to the disk before it returns (NORMAL could lose the last
    commits on a power cut). Autocommit; writers use explicit BEGIN IMMEDIATE (Store.tx). Every connection (also the
    per-thread ones) gets the same settings: they are per connection."""
    db = sqlite3.connect(path, timeout=30, isolation_level=None)
    db.execute("PRAGMA busy_timeout=30000")
    mode = db.execute("PRAGMA journal_mode=WAL").fetchone()[0]
    if str(mode).lower() != "wal":  # e.g. a network drive without shared memory: still safe with a rollback journal
        db.execute("PRAGMA journal_mode=DELETE")
    db.execute("PRAGMA synchronous=FULL")
    return db


def logs_dir() -> Path:
    d = app_dir() / "logs"
    d.mkdir(exist_ok=True)
    return d

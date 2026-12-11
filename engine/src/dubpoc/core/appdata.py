"""The user's app-data folder, where the job store and the usage meter live.

macOS   ~/Library/Application Support/Kodama/
Windows %APPDATA%\\Kodama\\
Linux   $XDG_DATA_HOME/Kodama/ (default ~/.local/share/Kodama/)
$KODAMA_HOME overrides all of them (tests, portable installs).
M7a: the app was called "AI Dub Studio" (folder AIDubStudio). The first start after the rename moves that folder to the
new name (jobs.db, voices, logs, settings) and leaves a link at the old name, so nothing is lost or split.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

APP = "Kodama"
OLD_APPS = ("AIDubStudio",)


def _base() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support"
    if sys.platform == "win32":
        return Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming")
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share")


def migrate(base: Path) -> None:
    """Move the old app-data folder to the new name once, and leave a link at the old name."""
    new = base / APP
    if new.exists():
        return
    for name in OLD_APPS:
        old = base / name
        if old.is_dir() and not old.is_symlink():
            try:
                old.rename(new)
                old.symlink_to(new, target_is_directory=True)
            except OSError:
                pass
            return


class RealDataInTest(RuntimeError):
    """A test reached the user's real app-data folder (jobs.db, voices, quotas): never allowed."""


def app_dir() -> Path:
    if os.environ.get("KODAMA_HOME"):
        d = Path(os.environ["KODAMA_HOME"])
    elif os.environ.get("PYTEST_CURRENT_TEST") or os.environ.get("DUBPOC_TESTING"):
        # Guard (M8b leak): tests always run in a temporary app-data folder (tests/conftest.py sets KODAMA_HOME for
        # every test, and step subprocesses inherit it). Without it a test would write into the user's Library.
        raise RealDataInTest("a test tried to use the real app-data folder; set KODAMA_HOME to a temporary folder")
    else:
        base = _base()
        migrate(base)
        d = base / APP
    d.mkdir(parents=True, exist_ok=True)
    return d


def db_path() -> Path:
    return app_dir() / "jobs.db"


def logs_dir() -> Path:
    d = app_dir() / "logs"
    d.mkdir(exist_ok=True)
    return d

"""The user's app-data folder, where the job store and the usage meter live.

macOS   ~/Library/Application Support/Kodama/
Windows %APPDATA%\\Kodama\\
Linux   $XDG_DATA_HOME/Kodama/ (default ~/.local/share/Kodama/)
$AIDUB_HOME overrides all of them (tests, portable installs).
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


def app_dir() -> Path:
    if os.environ.get("AIDUB_HOME"):
        d = Path(os.environ["AIDUB_HOME"])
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

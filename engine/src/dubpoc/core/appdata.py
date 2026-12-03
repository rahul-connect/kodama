"""The user's app-data folder, where the job store and the usage meter live.

macOS   ~/Library/Application Support/AIDubStudio/
Windows %APPDATA%\\AIDubStudio\\
Linux   $XDG_DATA_HOME/AIDubStudio/ (default ~/.local/share/AIDubStudio/)
$AIDUB_HOME overrides all of them (tests, portable installs).
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

APP = "AIDubStudio"


def app_dir() -> Path:
    if os.environ.get("AIDUB_HOME"):
        d = Path(os.environ["AIDUB_HOME"])
    elif sys.platform == "darwin":
        d = Path.home() / "Library" / "Application Support" / APP
    elif sys.platform == "win32":
        d = Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming") / APP
    else:
        d = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share") / APP
    d.mkdir(parents=True, exist_ok=True)
    return d


def db_path() -> Path:
    return app_dir() / "jobs.db"


def logs_dir() -> Path:
    d = app_dir() / "logs"
    d.mkdir(exist_ok=True)
    return d

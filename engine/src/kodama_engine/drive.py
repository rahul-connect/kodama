"""Optional Google Drive hand-off on the Mac.

If Google Drive for desktop is installed (or DRIVE_DIR is set in .env), prepare
copies job.zip into "My Drive/anime-dub/" and assemble picks results.zip up from
there, matching the notebook's USE_DRIVE option. Without it, everything still works
via manual upload/download.
"""

from __future__ import annotations

import os
from pathlib import Path

from dotenv import load_dotenv
from .paths import DATA_ROOT


FOLDER = "anime-dub"  # must match DRIVE_FOLDER in the notebook


def drive_dir() -> Path | None:
    load_dotenv(DATA_ROOT / ".env")
    if env := os.environ.get("DRIVE_DIR"):
        return Path(env).expanduser()
    roots = sorted((Path.home() / "Library" / "CloudStorage").glob("GoogleDrive-*/My Drive"))
    return roots[0] / FOLDER if len(roots) == 1 else None

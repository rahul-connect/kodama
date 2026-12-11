"""Follow moved dubs (docs/API.md `output_state`, `kodama_job`).

- Every dubbed MKV carries a hidden global tag with its job id (`mux.JOB_TAG`): a file dropped anywhere finds its job.
- Windows: the file ID (volume serial + NTFS file index) is kept when the dub is delivered; a moved file is found
  again by its ID (OpenFileById), the path is the fallback. macOS: the app keeps a bookmark and tells the engine.
- A dub in the Trash / Recycle Bin is "deleted" (the app offers Remove); only a dub found nowhere is "missing"
  ("Locate file…").
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

JOB_TAG = "KODAMA_JOB"


def job_tag(video: Path) -> str | None:
    """The Kodama job id hidden in a dubbed MKV, or None."""
    try:
        r = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format_tags", "-of", "json", str(video)],
                           capture_output=True, text=True, timeout=30)
        tags = (json.loads(r.stdout or "{}").get("format") or {}).get("tags") or {}
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    v = next((v for k, v in tags.items() if k.upper() == JOB_TAG), None)
    return v.strip() if isinstance(v, str) and v.strip().startswith("j_") else None


def file_id(path: Path) -> list[int] | None:
    """[volume, file index] on Windows (None elsewhere: the app's bookmark follows the file on macOS)."""
    if sys.platform != "win32":
        return None
    try:
        st = os.stat(path)
    except OSError:
        return None
    return [int(st.st_dev), int(st.st_ino)] if st.st_ino else None


def in_trash(path: Path) -> bool:
    parts = {p.lower() for p in Path(path).parts}
    return ".trash" in parts or "$recycle.bin" in parts or ".trashes" in parts


def trashed_copy(path: Path) -> Path | None:
    """macOS: a dub moved to the Trash keeps its name there (Finder adds a time to a duplicate name)."""
    trash = Path.home() / ".Trash"
    try:
        stem = Path(path).stem
        for p in trash.iterdir():
            if p.suffix.lower() == ".mkv" and (p.name == Path(path).name or p.stem.startswith(stem + " ")):
                return p
    except OSError:
        return None
    return None


def by_id(fid: list[int] | None) -> Path | None:
    """Windows: the current path of the file with this ID (OpenFileById + GetFinalPathNameByHandleW)."""
    if sys.platform != "win32" or not fid:
        return None
    try:  # pragma: no cover - Windows only
        import ctypes
        from ctypes import wintypes

        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        vol_serial, index = fid

        class FILE_ID_DESCRIPTOR(ctypes.Structure):  # noqa: N801
            _fields_ = [("dwSize", wintypes.DWORD), ("Type", ctypes.c_int), ("FileId", ctypes.c_longlong)]

        drives = k32.GetLogicalDrives()
        for i in range(26):
            if not drives & (1 << i):
                continue
            root = f"{chr(65 + i)}:\\"
            serial = wintypes.DWORD()
            if not k32.GetVolumeInformationW(root, None, 0, ctypes.byref(serial), None, None, None, 0):
                continue
            if serial.value != (vol_serial & 0xFFFFFFFF):
                continue
            hv = k32.CreateFileW(root, 0, 7, None, 3, 0x02000000, None)  # the volume (FILE_FLAG_BACKUP_SEMANTICS)
            if hv in (-1, 0):
                continue
            desc = FILE_ID_DESCRIPTOR(ctypes.sizeof(FILE_ID_DESCRIPTOR), 0, index)
            h = k32.OpenFileById(hv, ctypes.byref(desc), 0x80, 7, None, 0)
            k32.CloseHandle(hv)
            if h in (-1, 0):
                return None
            out = ctypes.create_unicode_buffer(1024)
            n = k32.GetFinalPathNameByHandleW(h, out, 1024, 0)
            k32.CloseHandle(h)
            return Path(out.value[4:] if out.value.startswith("\\\\?\\") else out.value) if n else None
    except Exception:  # noqa: BLE001 - following is a help; the path stays the fallback
        return None
    return None


def state(output: str | None, fid: list[int] | None = None) -> tuple[str | None, Path | None]:
    """("ok" | "moved" | "deleted" | "missing", the file's current path)."""
    if not output:
        return None, None
    p = Path(output)
    if p.is_file():
        return ("deleted", p) if in_trash(p) else ("ok", p)
    if (q := by_id(fid)) and q.is_file():
        return ("deleted", q) if in_trash(q) else ("moved", q)
    if q := trashed_copy(p):
        return "deleted", q
    return "missing", None

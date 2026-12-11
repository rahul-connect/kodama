"""Earlier versions of re-dubbed lines (docs/API.md "Line versions").

Before a re-dub changes lines, `snapshot` keeps each of them as it was dubbed: text, character, emotion,
keep-original, take fixes (seed, emotion reference, room) and a copy of its generated voice. They live in
`work/clips/<clip>/versions/` (`versions.json` + `<line>_<n>.wav`). Reverting makes a version's settings the
line's pending fix again (service.revert_line); nothing here touches the dub itself.
"""

from __future__ import annotations

import json
import shutil
import time
from pathlib import Path

from ..paths import DATA_ROOT

TAKE_KEYS = ("take_seed", "emo_ref_line", "emo_wide", "room_s", "force_bank")
FIELDS = ("dub_text", "character", "emotion_hint", "skip")
KEEP_PER_LINE = 10


def _dir(j) -> Path:
    return DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "versions"


def _load(j) -> dict:
    try:
        return json.loads((_dir(j) / "versions.json").read_text())
    except (OSError, ValueError):
        return {"lines": {}}


def _save(j, d: dict) -> None:
    p = _dir(j) / "versions.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps(d, ensure_ascii=False, indent=1))
    tmp.replace(p)


def counts(j) -> dict[int, int]:
    return {int(k): len(v) for k, v in _load(j)["lines"].items()}


def snapshot(j, line_ids: list[int]) -> int:
    """Keep the dubbed lines `line_ids` as they are now (before a re-dub). Returns how many were kept."""
    res = DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "results"
    try:
        report = json.loads((res / "report.json").read_text())
    except (OSError, ValueError):
        return 0
    if report.get("clip_id") not in (None, j.clip_id):
        return 0
    by_id = {ln["id"]: ln for ln in report.get("lines") or []}
    d = _load(j)
    n = 0
    for lid in line_ids:
        ln = by_id.get(lid)
        if ln is None:
            continue
        fields = {k: ln.get(k) for k in FIELDS}
        fields["skip"] = bool(fields["skip"])
        take = {k: ln[k] for k in TAKE_KEYS if ln.get(k) is not None} or None
        vs = d["lines"].setdefault(str(lid), [])
        if vs and all(vs[-1].get(k) == v for k, v in fields.items()) and vs[-1].get("take") == take:
            continue  # the same as the last kept version (e.g. a re-dub started again)
        ver = (vs[-1]["version"] + 1) if vs else 1
        audio = None
        wav = res / "lines" / f"{lid}.wav"
        if wav.exists() and not fields["skip"]:
            audio = f"{lid}_{ver}.wav"
            _dir(j).mkdir(parents=True, exist_ok=True)
            shutil.copy2(wav, _dir(j) / audio)
        vs.append({"version": ver, "at": round(time.time(), 1), **fields, "take": take, "audio": audio})
        for old in vs[:-KEEP_PER_LINE]:
            if old.get("audio"):
                (_dir(j) / old["audio"]).unlink(missing_ok=True)
        d["lines"][str(lid)] = vs[-KEEP_PER_LINE:]
        n += 1
    if n:
        _save(j, d)
    return n


def listing(j, lid: int) -> dict:
    out = []
    for v in _load(j)["lines"].get(str(lid), []):
        t = v.get("take") or {}
        take = {"new_take": t.get("take_seed") is not None, "stronger_emotion": bool(t.get("emo_wide")),
                "emotion_from": t.get("emo_ref_line"), "more_room": bool(t.get("room_s"))} if t else None
        out.append({"version": v["version"], "at": v["at"], "dub_text": v.get("dub_text"), "character": v.get("character"),
                    "emotion": v.get("emotion_hint"), "skip": bool(v.get("skip")), "take": take,
                    "audio": bool(v.get("audio") and (_dir(j) / v["audio"]).exists())})
    return {"line": lid, "versions": out}


def get(j, lid: int, version: int) -> dict | None:
    return next((v for v in _load(j)["lines"].get(str(lid), []) if v["version"] == version), None)


def audio_path(j, lid: int, version: int) -> Path | None:
    v = get(j, lid, version)
    p = _dir(j) / v["audio"] if v and v.get("audio") else None
    return p if p and p.exists() else None

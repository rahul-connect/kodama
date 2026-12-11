"""Opening/ending ranges: MKV chapters, song/karaoke subtitle styles and the music
marks (♪~ ... ~♪) that subtitle tracks in any language put around songs."""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import pysubs2

OP = re.compile(r"^\s*(op\d*|opening.*|intro|opening song|theme song)\s*$", re.I)
ED = re.compile(r"^\s*(ed\d*|ending.*|outro|credits|end credits|closing.*)\s*$", re.I)
SONG_STYLE = re.compile(r"(^|[^a-z])(op|ed|song|songs|kara|karaoke|lyrics?|opening|ending|insert)\d*([^a-z]|$)", re.I)
NOTE = re.compile(r"[♪♫♬]")
CREDIT = re.compile(r"\b(subtitles?|subtitle translation|translation|translated|subbed|captions?)\s+by\b", re.I)
TEXT_SUBS = ("subrip", "ass", "ssa", "webvtt", "mov_text")


def mmss(t: float) -> str:
    return f"{int(t // 60):02d}:{t % 60:05.2f}"


def parse_range(s: str) -> tuple[float, float]:
    m = re.fullmatch(r"\s*([\d:.]+)\s*-\s*([\d:.]+)\s*", s)
    if not m:
        raise ValueError(f"not a MM:SS-MM:SS range: {s!r}")

    def sec(x: str) -> float:
        v = 0.0
        for p in x.split(":"):
            v = v * 60 + float(p)
        return v

    a, b = sec(m[1]), sec(m[2])
    if b <= a:
        raise ValueError(f"range ends before it starts: {s!r}")
    return a, b


def chapters(video: Path) -> list[dict]:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_chapters", "-show_format", "-of", "json", str(video)],
                       capture_output=True, text=True, check=True)
    d = json.loads(r.stdout)
    t0 = float(d.get("format", {}).get("start_time") or 0.0)
    return [{"start": float(c["start_time"]) - t0, "end": float(c["end_time"]) - t0, "title": c.get("tags", {}).get("title", "")}
            for c in d.get("chapters", [])]


def _subs(video: Path):
    r = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "s", "-show_entries", "stream=index,codec_name",
                        "-of", "json", str(video)], capture_output=True, text=True, check=True)
    for s in json.loads(r.stdout).get("streams", []):
        if s.get("codec_name") in TEXT_SUBS:
            fmt = "ass" if s["codec_name"] in ("ass", "ssa") else "srt"
            t = subprocess.run(["ffmpeg", "-v", "error", "-i", str(video), "-map", f"0:{s['index']}", "-f", fmt, "-"],
                               capture_output=True, text=True, errors="replace").stdout
            if t.strip():
                yield s["index"], pysubs2.SSAFile.from_string(t, format_=fmt)


def song_marks(video: Path) -> list[dict]:
    """Song spans from music marks and song/karaoke styles, over all text tracks."""
    out = []
    for idx, subs in _subs(video):
        open_at = None
        for e in sorted(subs.events, key=lambda e: e.start):
            t = re.sub(r"[\s‎‏]", "", e.plaintext)
            if NOTE.search(t):
                if re.fullmatch(r"[♪♫♬]+[～〜~]", t):
                    open_at = e.start / 1000
                elif re.fullmatch(r"[～〜~][♪♫♬]+", t) and open_at is not None:
                    out.append({"start": open_at, "end": e.end / 1000, "why": f"♪ marks (track {idx})"})
                    open_at = None
                elif len(t) > 2:
                    out.append({"start": e.start / 1000, "end": e.end / 1000, "why": f"♪ lyrics (track {idx})"})
        for e in subs.events:
            if not e.is_comment and SONG_STYLE.search(e.style or ""):
                out.append({"start": e.start / 1000, "end": e.end / 1000, "why": f"style '{e.style}'"})
    # join lyric lines of one song; keep only song-length spans
    merged: list[dict] = []
    for m in sorted(out, key=lambda m: m["start"]):
        if merged and m["start"] - merged[-1]["end"] < 15:
            merged[-1]["end"] = max(merged[-1]["end"], m["end"])
        else:
            merged.append(dict(m))
    return [m for m in merged if 40 <= m["end"] - m["start"] <= 240]


def detect(video: Path, dialogue: list[dict]) -> list[dict]:
    """[{start, end, kind, why}]. A chapter that also holds dialogue after its song
    (next-episode preview) is cut back to the song."""
    marks, out, used = song_marks(video), [], set()
    for c in chapters(video):
        kind = "OP" if OP.match(c["title"]) else "ED" if ED.match(c["title"]) else None
        if not kind:
            continue
        a, b, why = c["start"], c["end"], f"chapter '{c['title']}'"
        for k, m in enumerate(marks):
            if min(b, m["end"]) - max(a, m["start"]) > 0.5 * (m["end"] - m["start"]):
                used.add(k)
                a, why = min(a, m["start"]), why + f" + {m['why']}"
                later = [d for d in dialogue if d["start"] >= m["end"] - 1 and d["end"] <= b + 1]
                b = m["end"] if later or m["end"] > b else b
                if later:
                    why += f"; {len(later)} dialogue line(s) after the song are dubbed"
                break
        else:
            inside = [d for d in dialogue if a < d["start"] < b]
            if inside:
                why += f"; CHECK: {len(inside)} subtitle line(s) inside and no song marks to tell lyrics from dialogue"
        out.append({"start": round(a, 3), "end": round(b, 3), "kind": kind, "why": why})
    for k, m in enumerate(marks):
        if k not in used:
            out.append({"start": m["start"], "end": m["end"], "kind": "song", "why": m["why"]})
    return sorted(out, key=lambda r: r["start"])


def apply_manual(found: list[dict], manual: list[str]) -> list[dict]:
    """A manual range replaces detected ranges it overlaps, otherwise it is added.
    'none' first clears everything that was detected."""
    out = [] if "none" in manual else list(found)
    for s in manual:
        if s != "none":
            a, b = parse_range(s)
            out = [r for r in out if r["why"] == "--keep-original" or min(b, r["end"]) <= max(a, r["start"])]
            out.append({"start": a, "end": b, "kind": "manual", "why": "--keep-original"})
    return sorted(out, key=lambda r: r["start"])


def kept(ln: dict, ranges: list[dict]) -> bool:
    d = max(0.01, ln["end"] - ln["start"])
    return any(min(ln["end"], r["end"]) - max(ln["start"], r["start"]) > 0.5 * d for r in ranges)

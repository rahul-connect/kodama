"""Final MKV: everything the source has, plus the AI dub audio and its subtitles."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

DUB = "English (AI dub)"
SEEK_PAST = 0.2
NOT_IN_MKV = {"mov_text": "srt", "tx3g": "srt", "eia_608": "srt"}  # subtitle codecs Matroska cannot hold


def probe(path: Path) -> dict:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_chapters", "-show_format", "-of", "json", str(path)],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"Cannot read {path}: {r.stderr.strip()}")
    return json.loads(r.stdout)


def original_audio(info: dict) -> int:
    """Stream index of the Japanese audio (not the AI dub): what gets dubbed and compared."""
    st = [s for s in info["streams"] if s["codec_type"] == "audio"
          and not s.get("tags", {}).get("title", "").startswith(DUB)]
    if not st:
        sys.exit("The video has no audio track.")
    jp = [s for s in st if s.get("tags", {}).get("language") in ("jpn", "ja", "jp")]
    main = [s for s in jp if not s.get("disposition", {}).get("comment")]
    return (main or jp or st)[0]["index"]


def origin(info: dict) -> float:
    """First timestamp of a file. ffmpeg counts time from here, stored timestamps don't."""
    return float(info["format"].get("start_time") or 0.0)


def keyframe_before(video: Path, t: float, t0: float = 0.0) -> float:
    """Copied video can only start on a keyframe: the last one at or before t."""
    if t <= 0:
        return 0.0
    r = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                        "-read_intervals", f"{max(0.0, t + t0 - 30)}%{t + t0 + 1}", "-of", "csv=p=0", str(video)],
                       capture_output=True, text=True)
    keys = [float(x.split(",")[0]) - t0 for x in r.stdout.split() if ",K" in x and not x.startswith("N/A")]
    return max((k for k in keys if k <= t + 1e-4), default=0.0)


def _flags(s: dict) -> str:
    """The stream's own flags, without 'default'."""
    on = [k for k, v in s.get("disposition", {}).items() if v and k != "default"]
    return "+".join(on) if on else "0"


def chapters(path: Path, info: dict, start: float, length: float, dub_end: float | None) -> None:
    ch, start = [], start + origin(info)
    for c in info.get("chapters", []):
        a, b = float(c["start_time"]) - start, float(c["end_time"]) - start
        if b > 0.001 and a < length:
            ch.append((max(0.0, a), min(length, b), c.get("tags", {}).get("title", "")))
    if dub_end is not None:
        cut = []
        for a, b, n in ch:
            cut.append((a, dub_end, n) if a < dub_end < b else (a, b, n))
        nxt = min([a for a, _, _ in cut if a > dub_end], default=length)
        ch = sorted([*(cut or [(0.0, dub_end, "English dub")]), (dub_end, nxt, "DUB ENDS HERE (Japanese from now on)")])

    def esc(t: str) -> str:
        return "".join("\\" + c if c in "=;#\\\n" else c for c in t)

    path.write_text(";FFMETADATA1\n" + "".join(
        f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={round(a * 1000)}\nEND={round(b * 1000)}\ntitle={esc(n)}\n" for a, b, n in ch))


def mux(source: Path, info: dict, seek: float, length: float, full: bool, dub_wav: Path, dub_srt: Path, chap: Path,
        extra: list[tuple[Path, str, str]], out: Path, title: str = DUB) -> None:
    by = {t: [s for s in info["streams"] if s["codec_type"] == t] for t in ("video", "audio", "subtitle", "attachment")}
    # ffmpeg seeks up to 0.13 s before -ss when a video has B-frames, which can land on the
    # keyframe before the wanted one. So: ask for a point after it, keep the packets in between
    # (copypriorss), drop what precedes the keyframe, and move the time axis back by the same amount.
    d = SEEK_PAST if seek else 0.0
    cut = [] if full else (["-ss", f"{seek + d:.6f}"] if seek else []) + ["-t", f"{length - d:.6f}"]
    off = ["-itsoffset", f"{-d:.6f}"] if d else []
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *cut, "-i", str(source),
           *off, "-i", str(dub_wav), *off, "-i", str(dub_srt), "-f", "ffmetadata", "-i", str(chap)]
    for s in by["video"]:
        cmd += ["-map", f"0:{s['index']}"]
    cmd += ["-map", "1:a:0"]
    for s in by["audio"]:
        cmd += ["-map", f"0:{s['index']}"]
    cmd += ["-map", "2:s:0"]
    for s in by["subtitle"]:
        cmd += ["-map", f"0:{s['index']}"]
    for s in by["attachment"]:
        cmd += ["-map", f"0:{s['index']}"]
    cmd += ["-map_metadata", "0", "-map_chapters", "3", "-c", "copy", "-c:a:0", "aac", "-b:a:0", "192k", "-c:s:0", "srt"]
    if d:
        early = f"noise=drop=lt(pts*tb\\,{-d - 0.0015:.6f})"
        cmd += ["-copypriorss", "1", "-output_ts_offset", f"{d:.6f}", "-bsf:v", early]
        for kind in ("a", "s"):
            for k in range(1, len(by["audio" if kind == "a" else "subtitle"]) + 1):
                cmd += [f"-bsf:{kind}:{k}", early]
    for k, s in enumerate(by["subtitle"], 1):
        if s["codec_name"] in NOT_IN_MKV:
            cmd += [f"-c:s:{k}", NOT_IN_MKV[s["codec_name"]]]
    # flags: only the two AI dub tracks are default; every other flag stays as it was
    for k, s in enumerate(by["video"]):
        cmd += [f"-disposition:v:{k}", _flags(s)]
    cmd += ["-disposition:a:0", "default", "-disposition:s:0", "default"]
    for kind, t in (("a", "audio"), ("s", "subtitle")):
        cmd += [f"-metadata:s:{kind}:0", "language=eng",
                f"-metadata:s:{kind}:0", f"title={title}"]
        for k, s in enumerate(by[t], 1):
            cmd += [f"-disposition:{kind}:{k}", _flags(s)]
    n = len(by["attachment"])
    for k, (path, name, mime) in enumerate(extra):
        cmd += ["-attach", str(path), f"-metadata:s:t:{n + k}", f"mimetype={mime}",
                f"-metadata:s:t:{n + k}", f"filename={name}"]
    tmp = out.with_suffix(".part.mkv")
    r = subprocess.run([*cmd, "-max_interleave_delta", "0",
                        # keep the source's timestamps: the AAC encoder delay (-23 ms) must not shift every track
                        "-avoid_negative_ts", "disabled", "-default_mode", "passthrough", str(tmp)],
                       capture_output=True, text=True)
    if r.returncode:
        tmp.unlink(missing_ok=True)
        sys.exit(f"ffmpeg mux failed:\n{r.stderr}")
    tmp.replace(out)  # the previous output is only replaced by a complete one


def track_table(path: Path) -> str:
    rows = []
    for s in probe(path)["streams"]:
        t, d = s.get("tags", {}), s.get("disposition", {})
        rows.append(f"  {s['index']:>2}  {s['codec_type']:<10} {s.get('codec_name', '-'):<10} {t.get('language', '-'):<4} "
                    f"{t.get('title') or t.get('filename') or '':<34} "
                    f"{' '.join(k for k, v in d.items() if v)}".rstrip())
    return "\n".join(rows)

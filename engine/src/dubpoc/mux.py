"""Final MKV: everything the source has, plus the AI dub audio and its subtitles."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

DUB = "English (AI dub)"
SEEK_PAST = 0.2
LANG3 = {"kor": "ko", "chi": "zh", "zho": "zh", "spa": "es", "fre": "fr", "fra": "fr", "ger": "de", "deu": "de",
         "por": "pt", "ita": "it", "rus": "ru", "tha": "th", "vie": "vi", "ind": "id", "ara": "ar", "hin": "hi"}
AI_SUBS = "English (AI)"
NOT_IN_MKV = {"mov_text": "srt", "tx3g": "srt", "eia_608": "srt"}  # subtitle codecs Matroska cannot hold


def probe(path: Path) -> dict:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_chapters", "-show_format", "-of", "json", str(path)],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"Cannot read {path}: {r.stderr.strip()}")
    return json.loads(r.stdout)


def original_audio(info: dict, index: int | None = None, lang: str | None = None) -> int:
    """Stream index of the source-language audio (not the AI dub): what gets dubbed and compared.
    `index`: the track the job chose (M6b `audio_track`); `lang`: its language (ISO 639-1), default Japanese."""
    st = [s for s in info["streams"] if s["codec_type"] == "audio"
          and not s.get("tags", {}).get("title", "").startswith(DUB)]
    if not st:
        sys.exit("The video has no audio track.")
    if index is not None and any(s["index"] == index for s in st):
        return index
    tags = {"ja": ("jpn", "ja", "jp")}.get(lang or "ja") or tuple(t for t, c in LANG3.items() if c == lang) + (lang,)
    jp = [s for s in st if s.get("tags", {}).get("language") in tags]
    main = [s for s in jp if not s.get("disposition", {}).get("comment")]
    if not jp and lang:  # untagged: the first track that is not tagged English
        jp = [s for s in st if s.get("tags", {}).get("language") not in ("eng", "en")]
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

JOB_TAG = "KODAMA_JOB"  # global Matroska tag with the Kodama job id (docs/API.md)


def mux(source: Path, info: dict, seek: float, length: float, full: bool, dub_wav: Path | None, dub_srt: Path, chap: Path,
        extra: list[tuple[Path, str, str]], out: Path, title: str = DUB, ai_subs: Path | None = None,
        audio_default: int | None = None) -> None:
    """video, [AI dub audio], every original audio, AI subtitles (`title`), [`ai_subs` "English (AI)": the English
    the dub was made from when the source had none], every original subtitle, attachments.
    No `dub_wav` (M6b subtitles-only): the original audio `audio_default` stays the default track."""
    by = {t: [s for s in info["streams"] if s["codec_type"] == t] for t in ("video", "audio", "subtitle", "attachment")}
    # ffmpeg seeks up to 0.13 s before -ss when a video has B-frames, which can land on the
    # keyframe before the wanted one. So: ask for a point after it, keep the packets in between
    # (copypriorss), drop what precedes the keyframe, and move the time axis back by the same amount.
    d = SEEK_PAST if seek else 0.0
    cut = [] if full else (["-ss", f"{seek + d:.6f}"] if seek else []) + ["-t", f"{length - d:.6f}"]
    off = ["-itsoffset", f"{-d:.6f}"] if d else []
    ins = [p for p in (dub_wav, dub_srt, ai_subs) if p is not None]
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *cut, "-i", str(source)]
    for p in ins:
        cmd += [*off, "-i", str(p)]
    nchap = len(ins) + 1
    cmd += ["-f", "ffmetadata", "-i", str(chap)]
    i_srt = 2 if dub_wav is not None else 1
    for s in by["video"]:
        cmd += ["-map", f"0:{s['index']}"]
    if dub_wav is not None:
        cmd += ["-map", "1:a:0"]
    for s in by["audio"]:
        cmd += ["-map", f"0:{s['index']}"]
    cmd += ["-map", f"{i_srt}:s:0"]
    if ai_subs is not None:
        cmd += ["-map", f"{i_srt + 1}:s:0"]
    for s in by["subtitle"]:
        cmd += ["-map", f"0:{s['index']}"]
    for s in by["attachment"]:
        cmd += ["-map", f"0:{s['index']}"]
    a0 = 1 if dub_wav is not None else 0  # first original audio
    s0 = 2 if ai_subs is not None else 1  # first original subtitle
    cmd += ["-map_metadata", "0", "-map_chapters", str(nchap), "-c", "copy", "-c:s:0", "srt"]
    if dub_wav is not None:
        cmd += ["-c:a:0", "aac", "-b:a:0", "192k"]
    if ai_subs is not None:
        cmd += ["-c:s:1", "srt"]
    if d:
        early = f"noise=drop=lt(pts*tb\\,{-d - 0.0015:.6f})"
        cmd += ["-copypriorss", "1", "-output_ts_offset", f"{d:.6f}", "-bsf:v", early]
        for k in range(a0, a0 + len(by["audio"])):
            cmd += [f"-bsf:a:{k}", early]
        for k in range(s0, s0 + len(by["subtitle"])):
            cmd += [f"-bsf:s:{k}", early]
    for k, s in enumerate(by["subtitle"], s0):
        if s["codec_name"] in NOT_IN_MKV:
            cmd += [f"-c:s:{k}", NOT_IN_MKV[s["codec_name"]]]
    # flags: only the AI tracks are default; every other flag stays as it was
    for k, s in enumerate(by["video"]):
        cmd += [f"-disposition:v:{k}", _flags(s)]
    cmd += ["-disposition:s:0", "default", "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", f"title={title}"]
    if dub_wav is not None:
        cmd += ["-disposition:a:0", "default", "-metadata:s:a:0", "language=eng", "-metadata:s:a:0", f"title={title}"]
    if ai_subs is not None:
        cmd += ["-disposition:s:1", "0", "-metadata:s:s:1", "language=eng", "-metadata:s:s:1", f"title={AI_SUBS}"]
    for k, s in enumerate(by["audio"], a0):
        on = _flags(s)
        if dub_wav is None and s["index"] == audio_default:
            on = "default" if on == "0" else f"default+{on}"
        cmd += [f"-disposition:a:{k}", on]
    for k, s in enumerate(by["subtitle"], s0):
        cmd += [f"-disposition:s:{k}", _flags(s)]
    n = len(by["attachment"])
    for k, (path, name, mime) in enumerate(extra):
        cmd += ["-attach", str(path), f"-metadata:s:t:{n + k}", f"mimetype={mime}",
                f"-metadata:s:t:{n + k}", f"filename={name}"]
    if job := os.environ.get("DUBPOC_JOB_ID"):  # hidden tag: a moved or renamed dub finds its job again
        cmd += ["-metadata", f"{JOB_TAG}={job}"]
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

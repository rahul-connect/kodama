"""Subtitle discovery, extraction and cleaning."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

import pysubs2

from .songs import CREDIT

SUB_EXTS = (".srt", ".ass", ".ssa", ".vtt")
NON_DIALOGUE_WORDS = ("sign", "song", "op", "ed", "kara", "title", "note", "typeset")
SKIP_TRACK_WORDS = ("sign", "song", "forced")
TYPESET_TAG = re.compile(r"\\(pos|move|org|clip|iclip|fad|fade|frz|frx|fry)\b|\\(an[1-9])")
KARAOKE_TAG = re.compile(r"\\(k|kf|ko|K)\d+")
OVERRIDE_BLOCK = re.compile(r"\{[^}]*\}")
HTML_TAG = re.compile(r"</?[a-zA-Z][^>]*>")
WS = re.compile(r"\s+")


@dataclass
class SubTrack:
    index: int  # absolute ffprobe stream index (what --sub-track takes)
    codec: str
    language: str
    title: str
    forced: bool


def find_external_subs(video: Path) -> Path | None:
    for ext in SUB_EXTS:
        cand = video.with_suffix(ext)
        if cand.exists():
            return cand
    all_subs = [p for p in video.parent.iterdir() if p.suffix.lower() in SUB_EXTS]
    return all_subs[0] if len(all_subs) == 1 else None


def list_sub_tracks(video: Path) -> list[SubTrack]:
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "s", "-show_entries",
         "stream=index,codec_name:stream_tags=language,title:stream_disposition=forced",
         "-of", "json", str(video)],
        check=True, capture_output=True, text=True,
    ).stdout
    tracks = []
    for s in json.loads(out).get("streams", []):
        tags = s.get("tags", {})
        tracks.append(SubTrack(
            index=s["index"], codec=s.get("codec_name", "?"),
            language=tags.get("language", "und"), title=tags.get("title", ""),
            forced=bool(s.get("disposition", {}).get("forced")),
        ))
    return tracks


def _word_in(words: tuple[str, ...], text: str) -> bool:
    tokens = re.findall(r"[a-z]+", text.lower())
    return any(w in tokens or (len(w) > 2 and w in text.lower()) for w in words)


def pick_sub_track(tracks: list[SubTrack]) -> SubTrack:
    def print_tracks() -> None:
        print("Subtitle tracks in this file:")
        for t in tracks:
            print(f"  --sub-track {t.index:<3} {t.language:<4} {t.codec:<8} {t.title!r}{' (forced)' if t.forced else ''}")

    eng = [t for t in tracks if t.language in ("eng", "en") or "english" in t.title.lower()]
    eng = [t for t in eng if not t.forced and not _word_in(SKIP_TRACK_WORDS, t.title)]
    if len(eng) == 1:
        return eng[0]
    preferred = [t for t in eng if re.search(r"full|dialog", t.title, re.I)]
    if len(preferred) == 1:
        return preferred[0]
    print_tracks()
    sys.exit("Could not pick an English dialogue subtitle track automatically. Re-run with --sub-track N.")


def extract_track(video: Path, track: SubTrack, dest_dir: Path) -> Path:
    ext = {"ass": ".ass", "ssa": ".ass", "subrip": ".srt", "webvtt": ".vtt", "mov_text": ".srt"}.get(track.codec)
    if ext is None:
        sys.exit(f"Subtitle track {track.index} is '{track.codec}' (image-based?) — need a text subtitle track.")
    dest = dest_dir / f"subs_track{track.index}{ext}"
    codec = "copy" if track.codec in ("ass", "ssa", "subrip", "webvtt") else "srt"
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(video),
         "-map", f"0:{track.index}", "-c:s", codec, str(dest)],
        check=True,
    )
    return dest


def _is_sign_text(text: str) -> bool:
    """SRT tracks put on-screen signs in ALL CAPS (e.g. 'TAKESHI SENDO DRESSING ROOM')."""
    letters = [c for c in text if c.isalpha()]
    return len(letters) >= 4 and all(c.isupper() for c in letters)


def clean_text(raw: str) -> str:
    t = raw.replace("\\N", " ").replace("\\n", " ").replace("\\h", " ")
    t = OVERRIDE_BLOCK.sub("", t)
    t = HTML_TAG.sub("", t)
    return WS.sub(" ", t).strip()


SPEAKER_DASH = re.compile(r"(?:^|\s)-(?=\S)")


def split_speakers(raw: str) -> list[str]:
    """'-Whoa!\\N-Oh, it's you' (or '-Whoa! -Oh, it's you') -> ['Whoa!', "Oh, it's you"]."""
    parts = [clean_text(p) for p in re.split(r"\\N|\n", raw)]
    parts = [p for p in parts if p]
    if len(parts) >= 2 and sum(p.startswith("-") for p in parts) >= 2:
        return [p.lstrip("-").strip() for p in parts]
    text = clean_text(raw)
    if text.startswith("-"):
        pieces = [p.strip() for p in SPEAKER_DASH.split(text) if p.strip()]
        if len(pieces) >= 2:
            return pieces
        return [text.lstrip("-").strip()]
    return [text]


# ASS "Name" (actor) values that say who speaks; abbreviations fansubbers use for roles
ROLE_NAMES = {"ann": "Announcer", "announcer": "Announcer", "comm": "Commentator", "commentator": "Commentator",
              "ref": "Referee", "referee": "Referee", "narr": "Narrator", "narrator": "Narrator"}
NOT_A_SPEAKER = re.compile(r"(?i)^(sign|signs|text|title|note|notes|tl ?note|song|op|ed|lyrics?|karaoke|default|main|"
                           r"italics?|top|flashback|thoughts?|\?|unknown|n/?a|-+)$")


def speaker_name(raw: str) -> str | None:
    """'Takamura' -> 'Takamura', 'ANN' -> 'Announcer', 'KIMURA' -> 'Kimura'; style-like or empty -> None."""
    n = re.sub(r"\s+", " ", (raw or "").strip())
    if not n or len(n) > 40 or NOT_A_SPEAKER.match(n) or not re.search(r"[A-Za-z]", n):
        return None
    if n.lower() in ROLE_NAMES:
        return ROLE_NAMES[n.lower()]
    if n.isupper() and len(n) > 3:
        n = " ".join(w.capitalize() for w in n.split())
    return n


def speaker_names(raw: str, count: int) -> list[str]:
    """The speaker of each of `count` dub lines from one event's Name field ('Aoki/Kimura' for two)."""
    if count == 1:
        n = speaker_name(raw)
        return [n] if n and not re.search(r"[/&+]", n) else []
    parts = [speaker_name(p) for p in re.split(r"\s*[/&+,;]\s*", raw or "")]
    return parts if len(parts) == count and all(parts) else []


def _proportional_split(start: float, end: float, texts: list[str]) -> list[tuple[float, float]]:
    weights = [max(1, sum(c.isalnum() for c in t)) for t in texts]
    total, dur, out, t = sum(weights), end - start, [], start
    for w in weights:
        nxt = t + dur * w / total
        out.append((round(t, 3), round(nxt, 3)))
        t = nxt
    return out


def load_clean_lines(sub_path: Path, start_s: float, duration_s: float) -> tuple[list[dict], list[dict]]:
    """Return (dub lines, display events). Dual-speaker events are split into one dub
    line per speaker (proportional timing; the Colab worker refines it with VAD)."""
    subs = pysubs2.load(str(sub_path))
    win_start, win_end = start_s * 1000, (start_s + duration_s) * 1000
    lines: list[dict] = []
    display: list[dict] = []
    seen: set[tuple[int, int, str]] = set()
    dropped: list[tuple[str, str]] = []

    for ev in sorted(subs.events, key=lambda e: e.start):
        if ev.is_comment or ev.end <= win_start or ev.start >= win_end:
            continue
        raw = ev.text
        meta = f"{ev.style} {ev.name}"
        text = clean_text(raw)
        reason = None
        if not text:
            reason = "empty"
        elif sub_path.suffix.lower() in (".ass", ".ssa") and _word_in(NON_DIALOGUE_WORDS, meta):
            reason = f"style/name '{meta.strip()}'"
        elif TYPESET_TAG.search(raw):
            reason = "typesetting tag"
        elif KARAOKE_TAG.search(raw):
            reason = "karaoke"
        elif _is_sign_text(text):
            reason = "ALL-CAPS sign"
        elif CREDIT.search(text):
            reason = "subtitle credit"
        if reason:
            dropped.append((reason, text or raw))
            continue

        s = max(ev.start, win_start) - win_start
        e = min(ev.end, win_end) - win_start
        key = (int(s), int(e), text)
        if key in seen:
            continue
        seen.add(key)
        s_sec, e_sec = round(s / 1000, 3), round(e / 1000, 3)
        display.append({"start": s_sec, "end": e_sec, "sub_text": text})
        speakers = split_speakers(raw)
        who = speaker_names(ev.name, len(speakers)) if sub_path.suffix.lower() in (".ass", ".ssa") else []
        if len(speakers) == 1:
            lines.append({"start": s_sec, "end": e_sec, "sub_text": speakers[0], **({"sub_speaker": who[0]} if who else {})})
            continue
        g = len(display)
        for k, ((a, b), spk) in enumerate(zip(_proportional_split(s_sec, e_sec, speakers), speakers)):
            lines.append({"start": a, "end": b, "sub_text": spk, **({"sub_speaker": who[k]} if who else {}),
                          "group": {"id": g, "index": k, "count": len(speakers), "start": s_sec, "end": e_sec}})
        print(f"Split dual-speaker subtitle into {len(speakers)} lines: {text}")

    keys = ("id", "start", "end", "duration", "sub_text", "sub_speaker", "group")
    for i, ln in enumerate(lines, 1):
        ln["id"] = i
        ln["duration"] = round(ln["end"] - ln["start"], 3)
    lines = [{k: ln[k] for k in keys if k in ln} for ln in lines]

    if dropped:
        print(f"Dropped {len(dropped)} non-dialogue events:")
        for reason, txt in dropped:
            print(f"  [{reason}] {txt[:70]}")
    return lines, display


def write_clip_subs(lines: list[dict], dest: Path) -> None:
    """Clip-relative English subtitle file (original subtitle text) for muxing."""
    ssa = pysubs2.SSAFile()
    for ln in lines:
        ssa.append(pysubs2.SSAEvent(start=int(ln["start"] * 1000), end=int(ln["end"] * 1000), text=ln["sub_text"]))
    ssa.save(str(dest))


def print_table(lines: list[dict], with_dub: bool = False) -> None:
    def ts(x: float) -> str:
        return f"{int(x // 60):02d}:{x % 60:05.2f}"

    print(f"\n{'id':>3}  {'start':>8}  {'end':>8}  {'dur':>5}  text")
    print("-" * 90)
    for ln in lines:
        tag = " [split]" if "group" in ln else ""
        print(f"{ln['id']:>3}  {ts(ln['start']):>8}  {ts(ln['end']):>8}  {ln['duration']:>5.2f}  {ln['sub_text']}{tag}")
        if with_dub:
            dub = "(SKIP — keep original audio)" if ln["skip"] else ln["dub_text"]
            words = len(ln["dub_text"].split())
            rate = f"{words / ln['duration']:.1f} w/s" if not ln["skip"] and ln["duration"] else ""
            src = "  (override)" if ln.get("override") else ""
            print(f"{'':>30}→ {dub}   [{ln['emotion_hint']}] {rate}{src}")
    print()

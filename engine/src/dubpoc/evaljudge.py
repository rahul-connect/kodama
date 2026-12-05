"""Advisory AI judge: Gemini watches the original and the dubbed clip and rates each
dubbed line for emotion match and naturalness. Video is sampled at ~1 fps by
Gemini, so it is explicitly told NOT to judge lip sync or timing."""

from __future__ import annotations

import hashlib
import json
import subprocess
import time
from pathlib import Path

from google.genai import types
from pydantic import BaseModel, Field

from .adapt import FALLBACK_MODELS, _client, model_name

MAX_CLIP_MB = 20


class JudgeLine(BaseModel):
    id: int
    flaw: str = Field(description="The most noticeable problem in the English line, concretely, or 'none'.")
    emotion_match: int = Field(description="1-5: does the English delivery carry the same emotion/intensity as the Japanese line?")
    naturalness: int = Field(description="1-5: does it sound like a natural human dub (prosody, pronunciation, no artifacts)?")
    note: str = Field(description="One short line explaining the scores.")


class JudgeResult(BaseModel):
    lines: list[JudgeLine]


SYSTEM = """\
You are an experienced anime dub director reviewing an AI-generated English dub.
You get two clips of the same scene: ORIGINAL (Japanese audio) and DUB (English AI
voice over the same music/effects), plus a table of the dubbed lines with times.

For every line id in the table, listen to the original Japanese line and the English
line at the same time range and score:
- flaw (write this FIRST): the most noticeable problem in the English line — e.g.
  mispronounced name, flat delivery vs. an angry original, rushed, robotic
  intonation, wrong age/gender feel, glitch, clipped word — or "none".
- emotion_match 1-5: same emotion and intensity (anger, nervousness, cockiness...)?
  5 = indistinguishable intent, 4 = same emotion, slightly weaker/stronger,
  3 = right emotion but clearly flat or over-acted, 2 = mostly wrong, 1 = wrong.
- naturalness 1-5: would a viewer accept it as a human dub? Judge prosody, pacing
  within the line, pronunciation (names!), robotic or glitchy artifacts.
  5 = indistinguishable from a professional human voice actor,
  4 = good, small synthetic tells, 3 = clearly synthetic but acceptable,
  2 = distracting problems, 1 = broken/unintelligible.
- note: one short sentence summarising the scores.

Calibration: this is AI-generated speech. A typical good AI line is a 3 or 4.
Give 5 only when you genuinely cannot tell it from a human actor. If a line has a
flaw, its score must reflect it. Scores that are all 5 are almost certainly wrong.

IMPORTANT: the video is sampled at about 1 frame per second, so do NOT judge lip
sync, mouth movement or exact timing. Judge only the voices. Be strict and
consistent; use the whole scale. Return exactly one entry per id in the table.
"""


def small_clip(mkv: Path, audio_stream: str, cache: Path, start: float, duration: float) -> Path:
    """Low-res, low-fps H.264 + mono AAC copy of (a window of) the clip."""
    st = mkv.stat()
    key = hashlib.sha1(f"{mkv}{st.st_size}{st.st_mtime}{audio_stream}{start:.2f}{duration:.2f}".encode()).hexdigest()[:12]
    dest = cache / f"clip_{key}.mp4"
    if dest.exists():
        return dest
    for height, abr in ((360, "96k"), (240, "64k")):
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{start:.3f}", "-i", str(mkv), "-t", f"{duration:.3f}",
                        "-map", "0:v:0", "-map", audio_stream, "-vf", f"scale=-2:{height},fps=2", "-c:v", "libx264",
                        "-preset", "veryfast", "-crf", "32", "-c:a", "aac", "-b:a", abr, "-ac", "1",
                        "-movflags", "+faststart", str(dest)], check=True)
        if dest.stat().st_size < MAX_CLIP_MB * 1e6:
            return dest
    dest.unlink()
    raise RuntimeError(f"The window is too long for the judge (over {MAX_CLIP_MB} MB)")


def judge(original: Path, dubbed: Path, lines: list[dict], cache_dir: Path) -> tuple[dict[int, dict], str]:
    """Returns ({line_id: {emotion_match, naturalness, note}}, model_used). Cached."""
    table = [{"id": l["id"], "start": round(l["start"], 2), "end": round(l["end"], 2),
              "subtitle_meaning": l["sub_text"], "english_line": l["dub_text"]}
             for l in lines if not l.get("skip")]
    if not table:
        return {}, "-"
    model = model_name()
    h = hashlib.sha256()
    for p in (original, dubbed):
        h.update(p.read_bytes())
    h.update(json.dumps([table, SYSTEM, model]).encode())
    cache = cache_dir / f"judge_{h.hexdigest()[:16]}.json"
    if cache.exists():
        d = json.loads(cache.read_text())
        return {int(k): v for k, v in d["lines"].items()}, d["model"] + " (cached)"

    contents = [
        "ORIGINAL clip (Japanese audio):",
        types.Part.from_bytes(data=original.read_bytes(), mime_type="video/mp4"),
        "DUB clip (English AI dub, same scene and timing):",
        types.Part.from_bytes(data=dubbed.read_bytes(), mime_type="video/mp4"),
        "Dubbed lines (times in seconds from clip start):\n" + json.dumps(table, ensure_ascii=False, indent=1),
    ]
    from . import llm  # noqa: PLC0415

    models = [m for m in [model] + [m for m in FALLBACK_MODELS if m != model] if not llm.gemini_out(m)]
    if not models:
        print("    AI judge skipped: Gemini's free daily quota is used up (it resets at midnight Pacific)")
        return {}, "failed"
    client = _client()
    last: Exception | None = None
    for rnd in range(3):
        quota_only = True
        for m in [m for m in models if not llm.gemini_out(m)]:
            try:
                resp = client.models.generate_content(
                    model=m, contents=contents,
                    config=types.GenerateContentConfig(system_instruction=SYSTEM, temperature=0.1,
                                                       response_mime_type="application/json",
                                                       response_schema=JudgeResult))
                res = resp.parsed if isinstance(resp.parsed, JudgeResult) else JudgeResult.model_validate_json(resp.text or "")
                out = {jl.id: {"emotion_match": min(5, max(1, jl.emotion_match)),
                               "naturalness": min(5, max(1, jl.naturalness)),
                               "note": (jl.note.strip() + ("" if jl.flaw.strip().lower() in ("none", "") else f" Flaw: {jl.flaw.strip()}"))}
                       for jl in res.lines}
                cache.write_text(json.dumps({"model": m, "lines": out}, ensure_ascii=False, indent=2))
                llm._meter(m, 1, True, "AI judge")  # counted like every other LLM request
                return out, m
            except Exception as e:  # noqa: BLE001
                last = e
                llm._meter(m, 1, False, "AI judge")
                quota_only = quota_only and llm.is_quota(e)
                if llm.is_quota(e):
                    llm.mark_gemini_out(m)  # also skipped by the next jobs until the reset
                print(f"    judge {m}: {type(e).__name__}: {str(e)[:100]}")
        if quota_only or rnd == 2:  # out of quota: another round would only fail again
            break
        time.sleep(20 * (rnd + 1))
    print(f"    AI judge failed: {last}")
    return {}, "failed"

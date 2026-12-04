"""M6b: works with any video (docs/API.md "POST /v1/source").

- `probe`: audio + subtitle tracks, the spoken language of each audio track (detected from a short sample with
  mlx-whisper when the tag is missing or wrong), subtitles classified as text / image, and the plan: how the
  English script is made (`subtitles` | `translate` | `transcribe` | `english`).
- `translate_subs`: other-language text subtitles -> English with the LLM chain (timing and speaker names kept).
- `transcribe`: no usable text subtitles -> mlx-whisper on this Mac (VAD-split), then the same translation;
  speakers from the series voice library (embeddings).
Results are cached in work/cache/ (per file + size + mtime, per text).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import numpy as np
from pydantic import BaseModel, Field

from .paths import COLAB_DIR, DATA_ROOT

sys.path.insert(0, str(COLAB_DIR))

def cache_dir() -> Path:
    """work/cache/source (follows $DUBPOC_DATA_ROOT set after import, as the tests do)."""
    root = Path(os.environ["DUBPOC_DATA_ROOT"]).resolve() if os.environ.get("DUBPOC_DATA_ROOT") else DATA_ROOT
    return root / "work" / "cache" / "source"
WHISPER_REPO = "mlx-community/whisper-large-v3-turbo"
SR = 16000
IMAGE_CODECS = {"hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "dvb_teletext", "pgssub"}
LANG = {"ja": "Japanese", "en": "English", "ko": "Korean", "zh": "Chinese", "es": "Spanish", "fr": "French",
        "de": "German", "pt": "Portuguese", "it": "Italian", "ru": "Russian", "ar": "Arabic", "hi": "Hindi",
        "th": "Thai", "vi": "Vietnamese", "id": "Indonesian", "pl": "Polish", "tr": "Turkish", "nl": "Dutch",
        "sv": "Swedish", "uk": "Ukrainian", "tl": "Tagalog", "ms": "Malay"}
TAG = {"jpn": "ja", "jap": "ja", "jp": "ja", "eng": "en", "kor": "ko", "chi": "zh", "zho": "zh", "cmn": "zh",
       "yue": "zh", "spa": "es", "fre": "fr", "fra": "fr", "ger": "de", "deu": "de", "por": "pt", "ita": "it",
       "rus": "ru", "ara": "ar", "hin": "hi", "tha": "th", "vie": "vi", "ind": "id", "pol": "pl", "tur": "tr",
       "dut": "nl", "nld": "nl", "swe": "sv", "ukr": "uk", "tgl": "tl", "fil": "tl", "may": "ms", "msa": "ms"}
TRANSCRIBE_NOTE = ("There are no text subtitles: the English is made from the speech (transcribed on this Mac, then "
                   "translated), so the quality may be lower than with subtitles.")


def lang_name(code: str | None) -> str:
    return LANG.get(code or "", code.upper() if code else "Unknown-language")


def from_tag(tag: str | None) -> str | None:
    t = (tag or "").strip().lower()
    if not t or t in ("und", "unk", "mis", "zxx", "mul"):
        return None
    return TAG.get(t) or (t if len(t) == 2 else None)


# ------------------------------------------------------------------ language of text
STOP = {
    "en": "the you and to is it that of what this are not have i'm don't me my be we your was he for with on",
    "es": "que de no la el es y en lo un por me se los las una con para está qué",
    "fr": "le la les de que et est pas je vous une un ne il ce qui des en c'est",
    "de": "der die das und ist nicht ich du ein eine zu es sie mit was wir den",
    "pt": "que não de o a é e um uma você eu para com se do da isso",
    "it": "che non di il la è e un una per sono mi ti ma cosa questo",
}


def text_language(text: str) -> str | None:
    """A small script / stop-word detector for subtitle text (enough to tell English from the rest)."""
    s = text or ""
    if len(s.strip()) < 3:
        return None
    count = lambda pat: len(re.findall(pat, s))  # noqa: E731
    kana, han, hangul = count(r"[぀-ヿ]"), count(r"[一-鿿]"), count(r"[가-힯]")
    cyr, arab, thai = count(r"[Ѐ-ӿ]"), count(r"[؀-ۿ]"), count(r"[฀-๿]")
    letters = max(1, count(r"\w"))
    if kana > 0.05 * letters:
        return "ja"
    if hangul > 0.2 * letters:
        return "ko"
    if han > 0.2 * letters:
        return "zh"
    if cyr > 0.3 * letters:
        return "ru"
    if arab > 0.3 * letters:
        return "ar"
    if thai > 0.3 * letters:
        return "th"
    words = re.findall(r"[a-zà-ÿ']+", s.lower())
    if not words:
        return None
    best, score = None, 0.0
    for code, w in STOP.items():
        sw = set(w.split())
        sc = sum(x in sw for x in words) / len(words)
        if sc > score:
            best, score = code, sc
    return best if score >= 0.08 else None


# ------------------------------------------------------------------ language of speech
def whisper_language(wave16k: np.ndarray) -> str | None:
    """The spoken language of a short sample (mlx-whisper on this Mac); None when there is no clear speech."""
    import mlx_whisper  # noqa: PLC0415

    if len(wave16k) < SR * 2 or float(np.sqrt(np.mean(wave16k ** 2))) < 1e-3:
        return None
    r = mlx_whisper.transcribe(wave16k.astype(np.float32), path_or_hf_repo=WHISPER_REPO, language=None,
                               condition_on_previous_text=False, verbose=None)
    text = (r.get("text") or "").strip()
    return r.get("language") if len(text) >= 4 else None


DETECT = whisper_language  # tests replace it (no model download)


def _ffprobe(video: Path) -> dict:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(video)],
                       capture_output=True, text=True)
    if r.returncode:
        raise ValueError(f"ffprobe could not read {video.name}: {r.stderr.strip()[-200:]}")
    return json.loads(r.stdout)


def _sample(video: Path, index: int, duration: float, seconds: float = 30.0) -> np.ndarray:
    """~30 s of one audio track: three 10 s pieces from the middle of the video (not the opening song)."""
    parts = []
    for frac in (0.35, 0.5, 0.65):
        t = max(0.0, min(duration - seconds / 3, duration * frac)) if duration > seconds else 0.0
        raw = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{t:.2f}", "-i", str(video), "-t", f"{seconds / 3:.2f}",
                              "-map", f"0:{index}", "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"],
                             capture_output=True).stdout
        parts.append(np.frombuffer(raw, dtype=np.float32))
        if duration <= seconds:
            break
    return np.concatenate(parts) if parts else np.zeros(0, np.float32)


def _sub_text(video: Path, index: int, limit: int = 4000) -> str:
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(video), "-map", f"0:{index}", "-f", "srt", "-"],
                       capture_output=True, text=True, errors="replace")
    txt = re.sub(r"^\d+\s*$|^[\d:,]+ --> [\d:,]+.*$|<[^>]+>|\{[^}]*\}", " ", r.stdout, flags=re.M)
    return " ".join(txt.split())[:limit]


def _key(video: Path) -> str:
    st = video.stat()
    return hashlib.sha1(f"{video.resolve()}:{st.st_size}:{int(st.st_mtime)}:v1".encode()).hexdigest()[:16]


def probe(video: Path | str) -> dict:
    """docs/API.md `POST /v1/source`."""
    video = Path(video).expanduser().resolve()
    if not video.exists():
        raise FileNotFoundError(str(video))
    cp = cache_dir() / f"{_key(video)}.json"
    if cp.exists():
        return json.loads(cp.read_text())
    info = _ffprobe(video)
    dur = float(info.get("format", {}).get("duration") or 0)
    audio, subs = [], []
    for s in info.get("streams", []):
        tags = s.get("tags", {}) or {}
        if s.get("codec_type") == "audio":
            if (tags.get("title") or "").startswith("English (AI dub)"):
                continue  # our own dub track
            tag = from_tag(tags.get("language"))
            try:
                det = DETECT(_sample(video, s["index"], dur))
            except Exception:  # noqa: BLE001 - detection is a help; the tag still counts
                det = None
            audio.append({"index": s["index"], "language": det or tag, "tag": tags.get("language"), "detected": det,
                          "title": tags.get("title"), "default": bool(s.get("disposition", {}).get("default"))})
        elif s.get("codec_type") == "subtitle":
            codec = s.get("codec_name") or ""
            kind = "image" if codec in IMAGE_CODECS else "text"
            lang = from_tag(tags.get("language"))
            if kind == "text":
                guess = text_language(_sub_text(video, s["index"]))
                lang = guess or lang
            subs.append({"index": s["index"], "language": lang, "tag": tags.get("language"), "kind": kind,
                         "codec": codec, "title": tags.get("title"),
                         "forced": bool(s.get("disposition", {}).get("forced"))})
    from . import subtitles  # noqa: PLC0415

    if ext := subtitles.find_external_subs(video):
        lang = text_language(" ".join(re.sub(r"\{[^}]*\}", " ", ext.read_text(errors="replace")).split())[:4000])
        subs.append({"index": None, "file": str(ext), "language": lang, "tag": None, "kind": "text",
                     "codec": ext.suffix.lstrip("."), "title": ext.name, "forced": False})
    out = {"file": str(video), "duration_s": round(dur, 2), "audio": audio, "subtitles": subs, "plan": plan(audio, subs)}
    cp.parent.mkdir(parents=True, exist_ok=True)
    cp.write_text(json.dumps(out, ensure_ascii=False, indent=1))
    return out


def _sub_name(s: dict) -> str:
    return f"{lang_name(s['language'])} subtitles" if s["language"] else "subtitles"


def plan(audio: list[dict], subs: list[dict]) -> dict:
    if not audio:
        return {"mode": None, "audio_track": None, "sub_track": None, "language": None, "summary": "No audio",
                "note": None, "can_dub": False, "can_subtitle": False, "reason": "This file has no audio track."}
    other = [a for a in audio if a["language"] != "en"]
    english_text = [s for s in subs if s["kind"] == "text" and s["language"] == "en" and not s.get("forced")]
    skip = ("sign", "song", "forced")  # subtitles.SKIP_TRACK_WORDS: not the dialogue track
    english_text.sort(key=lambda s: (any(w in (s["title"] or "").lower() for w in skip),
                                     not re.search(r"full|dialog", s["title"] or "", re.I)))
    if not other:  # only English speech
        a = audio[0]
        can_sub = not english_text
        return {"mode": "english", "audio_track": a["index"], "sub_track": None, "language": "en",
                "summary": "English audio" + (" · English subtitles" if english_text else " · no English subtitles"),
                "note": None, "can_dub": False, "can_subtitle": can_sub,
                "reason": "This video is already spoken in English, so there is nothing to dub."
                          + (" You can still add English subtitles made from the speech." if can_sub else "")}
    a = next((x for x in other if x["default"]), other[0])
    src = a["language"]
    head = f"{lang_name(src)} audio" if src else "Audio in an unknown language"
    keep_en = any(x["language"] == "en" for x in audio)
    tail = " · the English audio track is kept" if keep_en else ""
    if english_text:
        s = english_text[0]
        return {"mode": "subtitles", "audio_track": a["index"], "sub_track": s["index"], "subs_file": s.get("file"),
                "language": src, "summary": f"{head} · English subtitles{tail}", "note": None,
                "can_dub": True, "can_subtitle": False, "reason": None}
    texts = [s for s in subs if s["kind"] == "text" and not s.get("forced")]
    if texts:
        s = next((x for x in texts if x["language"] == src), texts[0])
        return {"mode": "translate", "audio_track": a["index"], "sub_track": s["index"], "subs_file": s.get("file"),
                "language": src, "summary": f"{head} · {_sub_name(s)} — they will be translated to English{tail}",
                "note": None, "can_dub": True, "can_subtitle": True, "reason": None}
    what = "image subtitles only (they cannot be read)" if any(s["kind"] == "image" for s in subs) else "no subtitles"
    return {"mode": "transcribe", "audio_track": a["index"], "sub_track": None, "language": src,
            "summary": f"{head} · {what} — English will be made from the speech{tail}", "note": TRANSCRIBE_NOTE,
            "can_dub": True, "can_subtitle": True, "reason": None}


# ------------------------------------------------------------------ translation (LLM chain)
class _Line(BaseModel):
    id: int
    english: str = Field(description="The line in natural, speakable English subtitle style.")


class _Lines(BaseModel):
    lines: list[_Line]


TRANSLATE_SYSTEM = ("You translate anime subtitles into natural English subtitles. Keep each line's meaning, tone "
                    "and length; keep character and place names as they are (romanised), spelled exactly as in the "
                    "series' name list when one is given; do not merge or split lines; return every id once.")


def translate(texts: list[dict], language: str | None, cache_dir: Path, names: list[str] | None = None) -> dict[int, str]:
    """[{id, text, speaker?}] -> {id: English}. Cached per text list. `names`: the series glossary's spellings
    (in the prompt, and fixed afterwards by `glossary.fix_spellings`)."""
    from . import glossary  # noqa: PLC0415
    from . import llm  # noqa: PLC0415

    if not texts:
        return {}
    names = sorted(set(names or []))
    key = hashlib.sha1(json.dumps([language, [(t["text"], t.get("speaker")) for t in texts], names], ensure_ascii=False)
                       .encode()).hexdigest()[:20]
    cp = cache_dir / f"translate_{key}.json"
    if cp.exists():
        return {int(k): glossary.fix_spellings(v, names) for k, v in json.loads(cp.read_text()).items()}
    known = (f"Names in this series (write them exactly like this): {', '.join(names)}\n") if names else ""

    def render(items: list) -> str:
        return (f"Source language: {lang_name(language)}\n{known}" + "\n".join(
            json.dumps({"id": t["id"], "text": t["text"], **({"speaker": t["speaker"]} if t.get("speaker") else {})},
                       ensure_ascii=False) for t in items))

    out, model = llm.ask("translate subtitles", texts, render, _Lines, system=TRANSLATE_SYSTEM, out_per_item=40)
    got = {x.id: glossary.fix_spellings(" ".join(x.english.split()), names) for x in out.lines if x.english.strip()}
    missing = [t["id"] for t in texts if t["id"] not in got]
    if len(missing) > 0.2 * len(texts):
        raise RuntimeError(f"the translation ({model}) left out {len(missing)} of {len(texts)} lines")
    cache_dir.mkdir(parents=True, exist_ok=True)
    cp.write_text(json.dumps(got, ensure_ascii=False))
    print(f"Translated {len(got)} subtitle line(s) from {lang_name(language)} to English ({model})")
    return got


def translate_subs(sub_path: Path, language: str | None, start: float, dur: float, dest: Path, cache_dir: Path,
                   names: list[str] | None = None) -> Path:
    """Other-language text subtitles -> English (timing, styles and speaker names kept) for the window
    [start - 80 s, start + dur + 30 s]."""
    import pysubs2  # noqa: PLC0415

    subs = pysubs2.load(str(sub_path))
    a, b = (start - 80) * 1000, (start + dur + 30) * 1000
    keep = [e for e in subs.events if not e.is_comment and e.end > a and e.start < b and e.plaintext.strip()]
    items = [{"id": i, "text": e.plaintext.replace("\n", " ").strip(), "speaker": e.name or None}
             for i, e in enumerate(keep)]
    eng = translate(items, language, cache_dir, names)
    out = pysubs2.SSAFile()
    out.styles = subs.styles
    out.info = subs.info
    for i, e in enumerate(keep):
        if i in eng:
            out.append(pysubs2.SSAEvent(start=e.start, end=e.end, text=eng[i], name=e.name, style=e.style))
    dest.parent.mkdir(parents=True, exist_ok=True)
    out.save(str(dest))
    return dest


# ------------------------------------------------------------------ transcription (mlx-whisper, VAD-split)
def speech_chunks(x: np.ndarray, max_s: float = 25.0, gap_s: float = 0.6) -> list[tuple[float, float]]:
    """Speech regions (Silero VAD), joined into chunks of at most `max_s`."""
    import vad  # noqa: PLC0415

    pr = vad.probs(x)
    fs = vad.FRAME / vad.SR
    regions, on, st = [], False, 0
    for i, p in enumerate(pr):
        if not on and p >= 0.5:
            on, st = True, i
        elif on and p < 0.35:
            on = False
            regions.append([st * fs, i * fs])
    if on:
        regions.append([st * fs, len(pr) * fs])
    regions = [r for r in regions if r[1] - r[0] >= 0.25]
    chunks: list[list[float]] = []
    for r in regions:
        if chunks and r[0] - chunks[-1][1] < gap_s and r[1] - chunks[-1][0] <= max_s:
            chunks[-1][1] = r[1]
        else:
            chunks.append(list(r))
    return [(max(0.0, a - 0.2), b + 0.2) for a, b in chunks]


def whisper_segments(x: np.ndarray, language: str | None) -> list[dict]:
    import mlx_whisper  # noqa: PLC0415

    r = mlx_whisper.transcribe(x.astype(np.float32), path_or_hf_repo=WHISPER_REPO, language=language,
                               condition_on_previous_text=False, verbose=None)
    return [{"start": float(s["start"]), "end": float(s["end"]), "text": s["text"].strip()}
            for s in r.get("segments", []) if s.get("text", "").strip()]


TRANSCRIBE = whisper_segments  # tests replace it


def transcribe(audio16k: np.ndarray, language: str | None, start: float, dest: Path, cache_dir: Path,
               names: dict | None = None, glossary_names: list[str] | None = None) -> Path:
    """Speech -> source-language segments -> English; writes an ASS file with absolute times (start + t).
    `names`: speaker names by segment start (from the voice library), written to the Name field."""
    import pysubs2  # noqa: PLC0415

    key = hashlib.sha1(audio16k[:: max(1, len(audio16k) // 50000)].tobytes() + str(language).encode()).hexdigest()[:20]
    cp = cache_dir / f"transcribe_{key}.json"
    if cp.exists():
        segs = json.loads(cp.read_text())
    else:
        segs = []
        for a, b in speech_chunks(audio16k):
            for s in TRANSCRIBE(audio16k[int(a * SR):int(b * SR)], language):
                segs.append({"start": round(a + s["start"], 3), "end": round(min(b, a + s["end"]), 3), "text": s["text"]})
        cache_dir.mkdir(parents=True, exist_ok=True)
        cp.write_text(json.dumps(segs, ensure_ascii=False))
    print(f"Transcribed {len(segs)} segment(s) of {lang_name(language)} speech on this Mac (mlx-whisper)")
    names = names if names is not None else {}
    items = [{"id": i, "text": s["text"], "speaker": names.get(i)} for i, s in enumerate(segs)]
    eng = translate(items, language, cache_dir, glossary_names) if language != "en" else \
        {i: s["text"] for i, s in enumerate(segs)}
    out = pysubs2.SSAFile()
    for i, s in enumerate(segs):
        if eng.get(i):
            out.append(pysubs2.SSAEvent(start=int((start + s["start"]) * 1000), end=int((start + s["end"]) * 1000),
                                        text=eng[i], name=names.get(i) or ""))
    dest.parent.mkdir(parents=True, exist_ok=True)
    out.save(str(dest))
    return dest


def segments_of(cache_dir: Path, audio16k: np.ndarray, language: str | None) -> list[dict]:
    """The transcribed segments (for naming speakers before translating); transcribes if needed."""
    key = hashlib.sha1(audio16k[:: max(1, len(audio16k) // 50000)].tobytes() + str(language).encode()).hexdigest()[:20]
    cp = cache_dir / f"transcribe_{key}.json"
    if not cp.exists():
        segs = []
        for a, b in speech_chunks(audio16k):
            for s in TRANSCRIBE(audio16k[int(a * SR):int(b * SR)], language):
                segs.append({"start": round(a + s["start"], 3), "end": round(min(b, a + s["end"]), 3), "text": s["text"]})
        cache_dir.mkdir(parents=True, exist_ok=True)
        cp.write_text(json.dumps(segs, ensure_ascii=False))
    return json.loads(cp.read_text())


def library_names(series: str, audio16k: np.ndarray, segs: list[dict], sim: float = 0.6, margin: float = 0.1) -> dict[int, str]:
    """Name segments after the series' library characters they clearly sound like (as the GPU worker does)."""
    from .core import voicelib  # noqa: PLC0415

    if not voicelib.exists(series):
        return {}
    an = voicelib.analyse(voicelib.load(series))
    cents = {n: a["centroid"] for n, a in an.items() if a["centroid"] is not None}
    if not cents:
        return {}
    out = {}
    for i, s in enumerate(segs):
        if s["end"] - s["start"] < 1.0:
            continue
        e = voicelib.EMBED(audio16k[int(s["start"] * SR):int(s["end"] * SR)])
        if e is None:
            continue
        u = e / (np.linalg.norm(e) + 1e-9)
        ranked = sorted(((float(u @ c), n) for n, c in cents.items()), reverse=True)
        if ranked[0][0] >= sim and (len(ranked) == 1 or ranked[0][0] - ranked[1][0] >= margin):
            out[i] = ranked[0][1]
    return out

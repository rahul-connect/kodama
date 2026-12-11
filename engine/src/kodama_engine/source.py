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
    """work/cache/source (follows $KODAMA_DATA_ROOT set after import, as the tests do)."""
    root = Path(os.environ["KODAMA_DATA_ROOT"]).resolve() if os.environ.get("KODAMA_DATA_ROOT") else DATA_ROOT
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
    """The spoken language of a short sample (Whisper on this computer: `stt`); None when there is no clear speech."""
    from . import stt  # noqa: PLC0415

    if len(wave16k) < SR * 2 or float(np.sqrt(np.mean(wave16k ** 2))) < 1e-3:
        return None
    r = stt.transcribe(wave16k, None, repo=WHISPER_REPO)
    text = (r.get("text") or "").strip()
    return r.get("language") if len(text) >= 4 else None


DETECT = whisper_language  # tests replace it (no model download)


def _ffprobe(video: Path) -> dict:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(video)],
                       capture_output=True, text=True)
    if r.returncode:
        raise ValueError(f"ffprobe could not read {video.name}: {r.stderr.strip()[-200:]}")
    return json.loads(r.stdout)


def _window(video: Path, index: int, t: float, seconds: float) -> np.ndarray:
    raw = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{t:.2f}", "-i", str(video), "-t", f"{seconds:.2f}",
                          "-map", f"0:{index}", "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"],
                         capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def sample_times(duration: float, n: int = 7, window: float = 20.0) -> list[float]:
    """Where to listen: `n` windows spread over the video, skipping the opening and ending songs (the first
    ~8 % / 90 s and the last ~10 % / 120 s of anything longer than 10 min)."""
    if duration <= window:
        return [0.0]
    lo, hi = 0.0, duration - window
    if duration > 600:
        lo, hi = max(90.0, duration * 0.08), duration - max(120.0, duration * 0.10) - window
    if hi <= lo:
        lo, hi = 0.0, duration - window
    n = max(1, min(n, int((hi - lo) / window) + 1))
    return [lo + (hi - lo) * (i + 0.5) / n for i in range(n)]


def _speech_only(x: np.ndarray, want_s: float = 10.0) -> np.ndarray:
    """The speech of a window (VAD), at most `want_s`; the whole window when VAD finds nothing or fails."""
    try:
        regions = (SPEECH or speech_chunks)(x)
    except Exception:  # noqa: BLE001 - VAD is a help: without it the window itself is used
        return x
    parts, got = [], 0.0
    for a, b in regions:
        seg = x[int(a * SR):int(b * SR)]
        parts.append(seg)
        got += len(seg) / SR
        if got >= want_s:
            break
    return np.concatenate(parts) if parts and got >= 2.0 else np.zeros(0, np.float32)


def detect_speech(video: Path, index: int, duration: float) -> dict:
    """The spoken language of one audio track by majority vote over several speech samples spread across the
    video. {"language", "votes": {lang: n}, "clear": bool}; language None when no sample had clear speech."""
    votes: dict[str, int] = {}
    asked = 0
    for t in sample_times(duration):
        x = _speech_only(_window(video, index, t, min(20.0, duration or 20.0)))
        if len(x) < SR * 2:
            continue
        asked += 1
        try:
            lang = DETECT(x)
        except Exception:  # noqa: BLE001 - one bad sample never decides
            lang = None
        if lang:
            votes[lang] = votes.get(lang, 0) + 1
    if not votes:
        return {"language": None, "votes": {}, "clear": False}
    best, n = max(votes.items(), key=lambda kv: kv[1])
    total = sum(votes.values())
    short = duration < 90  # a short clip: one sample hears most of the speech
    clear = n / total >= 0.6 and (n >= 3 or (short and n == total)) and n * 2 > asked
    return {"language": best, "votes": votes, "clear": clear}


SPEECH = None  # the VAD used by language detection: speech_chunks unless a test replaces it


def _sub_text(video: Path, index: int, limit: int = 4000) -> str:
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(video), "-map", f"0:{index}", "-f", "srt", "-"],
                       capture_output=True, text=True, errors="replace")
    txt = re.sub(r"^\d+\s*$|^[\d:,]+ --> [\d:,]+.*$|<[^>]+>|\{[^}]*\}", " ", r.stdout, flags=re.M)
    return " ".join(txt.split())[:limit]


def _key(video: Path) -> str:
    st = video.stat()
    return hashlib.sha1(f"{video.resolve()}:{st.st_size}:{int(st.st_mtime)}:v2".encode()).hexdigest()[:16]


def probe(video: Path | str) -> dict:
    """docs/API.md `POST /v1/source`."""
    video = Path(video).expanduser().resolve()
    if not video.exists():
        raise FileNotFoundError(str(video))
    cp = cache_dir() / f"{_key(video)}.json"
    if cp.exists():
        out = json.loads(cp.read_text())
        out["plan"] = plan(out["audio"], out["subtitles"])  # the wording may have changed since it was cached
        return out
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
                d = detect_speech(video, s["index"], dur)
            except Exception:  # noqa: BLE001 - detection is a help; the tag still counts
                d = {"language": None, "votes": {}, "clear": False}
            det = d["language"]
            # the speech wins over the tag; the tag is only a hint when the speech is unclear
            lang = det if det and (d["clear"] or not tag or det == tag) else (tag or det)
            # sure: the speech says so clearly (or a non-English tag agrees with it); English is only ever *clearly*
            # English from the speech itself, never from a tag (a mislabelled "eng" track must not block a dub)
            sure = bool(det and lang == det and (d["clear"] or (det == tag and det != "en")))
            note = None
            if det and tag and det != tag and lang == det:
                note = f"The track is labelled {lang_name(tag)}, but the speech is {lang_name(det)}."
            audio.append({"index": s["index"], "language": lang, "tag": tags.get("language"), "detected": det,
                          "votes": d["votes"], "sure": sure, "note": note, "number": len(audio) + 1,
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


def track_name(a: dict, number: int | None = None) -> str:
    return f"{lang_name(a['language']) if a.get('language') else '?'} (track {a.get('number') or number or 1})"


def pick_track(audio: list[dict]) -> dict:
    """The track to dub from: the original / default non-English one."""
    pool = [a for a in audio if a["language"] != "en"] or audio  # any track not (labelled or heard as) English
    return next((x for x in pool if x["default"]), pool[0])


def plan(audio: list[dict], subs: list[dict], track: int | None = None, language: str | None = None,
         force: bool = False) -> dict:
    """How the English script is made. `track` / `language` / `force` are the user's choices on the add-video card
    (they always win): the audio track, its spoken language, "Dub anyway" for a video Kodama thinks is English."""
    if not audio:
        return {"mode": None, "audio_track": None, "sub_track": None, "language": None, "summary": "No audio",
                "note": None, "can_dub": False, "can_subtitle": False, "reason": "This file has no audio track.",
                "other_audio": [], "sure": False}
    a = next((x for x in audio if x["index"] == track), None) or pick_track(audio)
    number = next(i for i, x in enumerate(audio, 1) if x["index"] == a["index"])
    if language:
        a = {**a, "language": language, "sure": True, "note": None}
    src = a["language"]
    sure = bool(a.get("sure", True)) or bool(language)
    others = [x for x in audio if x["index"] != a["index"]]
    other_names = [lang_name(x["language"]) if x["language"] else f"track {x.get('number') or i}"
                   for i, x in enumerate(audio, 1) if x["index"] != a["index"]]
    kept = f" · Other audio kept: {', '.join(other_names)}" if others else ""
    head = f"Dubbing: {track_name(a, number)} → English" if len(audio) > 1 else \
        (f"{lang_name(src)} audio" if src and sure else "Audio in an unknown language" if not src else f"{lang_name(src)} audio (probably)")
    base = {"audio_track": a["index"], "other_audio": other_names, "sure": sure, "track_note": a.get("note")}
    english_text = [s for s in subs if s["kind"] == "text" and s["language"] == "en" and not s.get("forced")]
    skip = ("sign", "song", "forced")  # subtitles.SKIP_TRACK_WORDS: not the dialogue track
    english_text.sort(key=lambda s: (any(w in (s["title"] or "").lower() for w in skip),
                                     not re.search(r"full|dialog", s["title"] or "", re.I)))
    if src == "en" and sure and not force:  # clearly English speech: nothing to dub (unless the user says so)
        can_sub = not english_text
        return {**base, "mode": "english", "sub_track": None, "language": "en",
                "summary": head + (" · English subtitles" if english_text else " · no English subtitles"),
                "note": None, "can_dub": False, "can_subtitle": can_sub, "can_force": True,
                "reason": "This video is already spoken in English, so there is nothing to dub."
                          + (" You can still add English subtitles made from the speech." if can_sub else "")}
    if src == "en":  # unsure, or "Dub anyway": dub, never block
        src = None if not force else "en"
    if english_text:
        s = english_text[0]
        return {**base, "mode": "subtitles", "sub_track": s["index"], "subs_file": s.get("file"),
                "language": src, "summary": f"{head} · English subtitles{kept}", "note": None,
                "can_dub": True, "can_subtitle": False, "reason": None}
    texts = [s for s in subs if s["kind"] == "text" and not s.get("forced")]
    if texts:
        s = next((x for x in texts if x["language"] == src), texts[0])
        return {**base, "mode": "translate", "sub_track": s["index"], "subs_file": s.get("file"),
                "language": src, "summary": f"{head} · {_sub_name(s)} — they will be translated to English{kept}",
                "note": None, "can_dub": True, "can_subtitle": True, "reason": None}
    what = "image subtitles only (they cannot be read)" if any(s["kind"] == "image" for s in subs) else "no subtitles"
    return {**base, "mode": "transcribe", "sub_track": None, "language": src,
            "summary": f"{head} · {what} — English will be made from the speech{kept}", "note": TRANSCRIBE_NOTE,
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


# ------------------------------------------------------------------ transcription (Whisper by platform, VAD-split)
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
    from . import stt  # noqa: PLC0415

    r = stt.transcribe(x, language, repo=WHISPER_REPO)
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
        # saved after every speech chunk: a paused / stopped / failed run goes on from the last finished chunk
        part = cache_dir / f"transcribe_{key}.part.json"
        saved = json.loads(part.read_text()) if part.exists() else {"done": 0, "segs": []}
        segs, done = list(saved["segs"]), int(saved["done"])
        if done:
            print(f"Reusing saved work: {done} speech chunk(s) already transcribed")
        cache_dir.mkdir(parents=True, exist_ok=True)
        for i, (a, b) in enumerate(speech_chunks(audio16k)):
            if i < done:
                continue
            for s in TRANSCRIBE(audio16k[int(a * SR):int(b * SR)], language):
                segs.append({"start": round(a + s["start"], 3), "end": round(min(b, a + s["end"]), 3), "text": s["text"]})
            part.write_text(json.dumps({"done": i + 1, "segs": segs}, ensure_ascii=False))
        cp.write_text(json.dumps(segs, ensure_ascii=False))
        part.unlink(missing_ok=True)
    from . import stt  # noqa: PLC0415

    print(f"Transcribed {len(segs)} segment(s) of {lang_name(language)} speech on this computer ({stt.label()})")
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


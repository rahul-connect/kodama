"""Audio measurements for the evaluator (CPU / Apple GPU, no PyTorch).

- decode tracks from the MKV with ffmpeg (16 kHz mono float32)
- Silero VAD (ONNX) for voice start/end
- loudness, Japanese-bleed correlation
- mlx-whisper transcription + language ID, word error rate
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from functools import lru_cache
from pathlib import Path

import numpy as np

from .paths import COLAB_DIR

SR = 16000
MODELS = Path(os.environ.get("DUBPOC_MODELS", Path.home() / ".cache" / "dubpoc" / "models"))
WHISPER_REPO = "mlx-community/whisper-large-v3-turbo"


# ------------------------------------------------------------------ decoding
def decode(path: Path, stream: str | None = None) -> np.ndarray:
    """Decode an audio stream (e.g. '0:a:0') to 16 kHz mono float32."""
    # Always the mean of the channels. ffmpeg's own "-ac 1" sums stereo 3 dB louder when the
    # output is float than when it is 16-bit, so a stored mono file and a decoded stereo track
    # would not be comparable.
    cmd = ["ffmpeg", "-v", "error", "-i", str(path)]
    if stream:
        cmd += ["-map", stream]
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", stream.split(":", 1)[1] if stream else "a:0",
                            "-show_entries", "stream=channels", "-of", "csv=p=0", str(path)], capture_output=True, text=True)
    if (n := int(probe.stdout.split(",")[0].split()[0])) > 1:
        cmd += ["-af", ("aformat=channel_layouts=stereo," if n > 2 else "") + "pan=mono|c0=0.5*c0+0.5*c1"]
    cmd += ["-ar", str(SR), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def fit(x: np.ndarray, n: int) -> np.ndarray:
    return x[:n] if len(x) >= n else np.pad(x, (0, n - len(x)))


def best_lag(a: np.ndarray, b: np.ndarray, max_lag_s: float = 0.1) -> int:
    """Lag (samples) to apply to `a` so it lines up with `b` (they share a background)."""
    n = min(len(a), len(b), 180 * SR)  # three minutes are plenty, and keep the FFT small on 8 GB
    size = 1 << int(np.ceil(np.log2(2 * n)))
    fa, fb = np.fft.rfft(a[:n], size), np.fft.rfft(b[:n], size)
    cc = np.fft.irfft(fb * np.conj(fa), size)
    m = int(max_lag_s * SR)
    cand = np.concatenate([cc[-m:], cc[: m + 1]])  # lags -m..m
    return int(np.argmax(cand)) - m


def shift(x: np.ndarray, lag: int) -> np.ndarray:
    if lag > 0:
        return np.concatenate([np.zeros(lag, dtype=x.dtype), x[:-lag]])
    if lag < 0:
        return np.concatenate([x[-lag:], np.zeros(-lag, dtype=x.dtype)])
    return x


def cut(x: np.ndarray, a: float, b: float) -> np.ndarray:
    return x[max(0, int(a * SR)) : max(0, int(b * SR))]


# ------------------------------------------------------------------ VAD
# One Silero implementation shared with prepare and the Colab worker (colab/vad.py).
sys.path.insert(0, str(COLAB_DIR))
import vad as _vad  # noqa: E402

FRAME = _vad.FRAME
vad_probs = _vad.probs
speech_span = _vad.span


# ------------------------------------------------------------------ levels
def db(x: np.ndarray) -> float | None:
    if len(x) < SR * 0.1:
        return None
    r = float(np.sqrt(np.mean(x.astype(np.float64) ** 2)))
    return 20 * np.log10(r) if r > 1e-6 else None


def bleed(eng: np.ndarray, vocals: np.ndarray) -> float | None:
    """Fraction of the original Japanese voice present in the English track:
    least-squares gain of vocals inside eng (dub/background are ~uncorrelated with it)."""
    n = min(len(eng), len(vocals))
    v = vocals[:n].astype(np.float64)
    vv = float(v @ v)
    if n < SR * 0.2 or vv < 1e-4:
        return None
    return max(0.0, float(eng[:n].astype(np.float64) @ v) / vv)


# ------------------------------------------------------------------ text / WER
CONTRACTIONS = {
    "it's": "it is", "i'm": "i am", "don't": "do not", "didn't": "did not", "can't": "can not", "cannot": "can not",
    "won't": "will not", "you're": "you are", "he's": "he is", "she's": "she is", "that's": "that is",
    "what's": "what is", "who's": "who is", "we're": "we are", "they're": "they are", "i've": "i have",
    "i'll": "i will", "i'd": "i would", "we'd": "we would", "you'd": "you would", "he'd": "he would",
    "isn't": "is not", "wasn't": "was not", "aren't": "are not", "doesn't": "does not", "let's": "let us",
    "there's": "there is", "here's": "here is", "wanna": "want to", "gonna": "going to", "gotta": "got to",
    "you've": "you have", "we've": "we have", "couldn't": "could not", "shouldn't": "should not",
    "wouldn't": "would not", "ok": "okay",
}


def normalize(text: str) -> list[str]:
    t = text.lower().replace("’", "'").replace("…", " ")
    t = re.sub(r"[-–—]", " ", t)
    t = re.sub(r"[^a-z0-9' ]", " ", t)
    words: list[str] = []
    for w in t.split():
        w = w.strip("'")
        if not w:
            continue
        words.extend(CONTRACTIONS.get(w, w).split())
    out: list[str] = []
    for i, w in enumerate(words):  # collapse stammers: "g good" -> "good", "i i see" -> "i see"
        nxt = words[i + 1] if i + 1 < len(words) else ""
        if len(w) <= 2 and nxt and nxt != w and nxt.startswith(w):
            continue
        if len(w) <= 2 and nxt == w:
            continue
        out.append(w)
    return out


def word_errors(ref: list[str], hyp: list[str]) -> int:
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
            prev, d[j] = d[j], cur
    return d[len(hyp)]


STOP_CAPS = {"I", "Oh", "Hey", "Huh", "What", "Right", "The", "He", "She", "You", "It", "Can", "Pass", "Who",
             "Quite", "Here", "Ranked", "Congratulations", "Champion", "Um", "Whoa", "Sounds", "G", "U"}


def proper_nouns(texts: list[str]) -> list[str]:
    names: dict[str, int] = {}
    for t in texts:
        for w in re.findall(r"\b[A-Z][a-z]{2,}\b", t):
            if w not in STOP_CAPS:
                names[w] = names.get(w, 0) + 1
    return sorted(names, key=lambda w: -names[w])


# ------------------------------------------------------------------ whisper
@lru_cache(maxsize=1)
def _whisper_model(repo: str):
    from mlx_whisper import load_models  # noqa: PLC0415

    return load_models.load_model(repo)


def transcribe_words(x: np.ndarray, repo: str = WHISPER_REPO, names: list[str] | None = None) -> list[dict]:
    """Word list [{word, start, end}] for the whole track (English forced)."""
    import mlx_whisper  # noqa: PLC0415

    prompt = ("Anime dub. Names: " + ", ".join(names) + ".") if names else None
    r = mlx_whisper.transcribe(x, path_or_hf_repo=repo, language="en", word_timestamps=True,
                               condition_on_previous_text=False, initial_prompt=prompt, verbose=None)
    return [{"word": w["word"].strip(), "start": float(w["start"]), "end": float(w["end"])}
            for s in r["segments"] for w in s.get("words", [])]


def language_probs(x: np.ndarray, repo: str = WHISPER_REPO) -> dict[str, float]:
    """Whisper language-ID probabilities for a short clip."""
    import mlx.core as mx  # noqa: PLC0415
    from mlx_whisper import audio, decoding  # noqa: PLC0415

    m = _whisper_model(repo)
    mel = audio.log_mel_spectrogram(x.astype(np.float32), n_mels=m.dims.n_mels)
    mel = audio.pad_or_trim(mel, audio.N_FRAMES, axis=-2).astype(mx.float16)
    _, probs = decoding.detect_language(m, mel)
    return probs if isinstance(probs, dict) else probs[0]

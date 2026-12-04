"""Speech-to-text on this computer, by platform (M7b).

- Apple Silicon Macs: mlx-whisper (Apple GPU).
- Intel Macs and Windows: faster-whisper on the CPU (CTranslate2, int8; no PyTorch).

Both give the same results format (mlx-whisper's): {"text", "language", "segments": [{"start", "end", "text",
"words": [{"word", "start", "end", "probability"}]}]}. The backend is picked automatically; `$DUBPOC_STT`
(`mlx` | `faster`) overrides it. The model is Whisper large-v3-turbo on both.
"""
from __future__ import annotations

import os
import platform
import sys
from functools import lru_cache

import numpy as np

MLX_REPO = "mlx-community/whisper-large-v3-turbo"
FASTER_MODEL = "large-v3-turbo"


def backend() -> str:
    """`mlx` on Apple Silicon, `faster` everywhere else."""
    forced = os.environ.get("DUBPOC_STT", "").strip().lower()
    if forced in ("mlx", "faster"):
        return forced
    return "mlx" if sys.platform == "darwin" and platform.machine() == "arm64" else "faster"


def label() -> str:
    """For messages and reports: which tool did the transcription."""
    return "mlx-whisper" if backend() == "mlx" else "faster-whisper (CPU)"


def faster_name(repo: str) -> str:
    """An mlx-community repo name -> the matching faster-whisper model name."""
    if "/" not in repo:
        return repo
    name = repo.split("/", 1)[1]
    return name.removeprefix("whisper-").removesuffix("-mlx") or FASTER_MODEL


@lru_cache(maxsize=2)
def _faster_model(name: str):
    from faster_whisper import WhisperModel  # noqa: PLC0415

    return WhisperModel(name, device="cpu", compute_type="int8", cpu_threads=max(1, (os.cpu_count() or 4) - 1))


def transcribe(x: np.ndarray, language: str | None = None, *, repo: str = MLX_REPO, word_timestamps: bool = False,
               initial_prompt: str | None = None) -> dict:
    """16 kHz mono float32 -> the results dict (see the module doc). `language=None` detects it."""
    x = x.astype(np.float32)
    if backend() == "mlx":
        import mlx_whisper  # noqa: PLC0415

        return mlx_whisper.transcribe(x, path_or_hf_repo=repo, language=language, word_timestamps=word_timestamps,
                                      condition_on_previous_text=False, initial_prompt=initial_prompt, verbose=None)
    m = _faster_model(faster_name(repo))
    segs, info = m.transcribe(x, language=language, word_timestamps=word_timestamps, condition_on_previous_text=False,
                              initial_prompt=initial_prompt, vad_filter=False, beam_size=5)
    out = []
    for s in segs:
        words = [{"word": w.word, "start": float(w.start), "end": float(w.end), "probability": float(w.probability)}
                 for w in (s.words or [])]
        out.append({"start": float(s.start), "end": float(s.end), "text": s.text, "words": words})
    return {"text": "".join(s["text"] for s in out), "language": info.language, "segments": out}


def language_probs(x: np.ndarray, repo: str = MLX_REPO) -> dict[str, float]:
    """Whisper language-ID probabilities for a short clip (first 30 s)."""
    x = x.astype(np.float32)
    if backend() == "mlx":
        import mlx.core as mx  # noqa: PLC0415
        from mlx_whisper import audio, decoding  # noqa: PLC0415

        m = _mlx_model(repo)
        mel = audio.log_mel_spectrogram(x, n_mels=m.dims.n_mels)
        mel = audio.pad_or_trim(mel, audio.N_FRAMES, axis=-2).astype(mx.float16)
        _, probs = decoding.detect_language(m, mel)
        return probs if isinstance(probs, dict) else probs[0]
    _, _, probs = _faster_model(faster_name(repo)).detect_language(x[: 30 * 16000])
    return {lang: float(p) for lang, p in probs}


@lru_cache(maxsize=1)
def _mlx_model(repo: str):
    from mlx_whisper import load_models  # noqa: PLC0415

    return load_models.load_model(repo)

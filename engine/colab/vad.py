"""Silero VAD (ONNX) — shared by prepare (Mac, on the mixed clip audio), the Colab
worker (on separated vocals) and the evaluator, so "Japanese voice start/end" means
the same thing everywhere. Needs only numpy + onnxruntime (+ ffmpeg for decoding).

CLI (used by the worker, run with a Python that has onnxruntime):
    python vad.py --audio vocals.wav --windows windows.json --out spans.json
windows.json: [{"id": 3, "a": 10.1, "b": 12.9}, ...]  ->  spans.json: {"3": [10.42, 12.71] | null}
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import urllib.request
from functools import lru_cache
from pathlib import Path

import numpy as np

SR = 16000
FRAME = 512  # 32 ms
SILERO_URL = "https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx"


def models_dir() -> Path:
    return Path(os.environ.get("KODAMA_MODELS", Path.home() / ".cache" / "kodama" / "models"))


def load16k(path: str | Path) -> np.ndarray:
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"],
                         check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def _fetch(url: str, dest: Path, tries: int = 3) -> None:
    """Download with a real User-Agent (some servers refuse Python's default one), 3 tries with a growing pause."""
    import time  # noqa: PLC0415

    for attempt in range(1, tries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Kodama/1.0 (+https://github.com/rahul-connect/kodama)"})
            with urllib.request.urlopen(req, timeout=60) as r, open(dest, "wb") as f:  # noqa: S310 - fixed https URL
                f.write(r.read())
            return
        except OSError:
            if attempt == tries:
                raise
            time.sleep(2 * attempt)


@lru_cache(maxsize=1)
def _session():
    import onnxruntime as ort  # noqa: PLC0415

    p = models_dir() / "silero_vad.onnx"
    if not p.exists():
        p.parent.mkdir(parents=True, exist_ok=True)
        tmp = p.with_suffix(".part")
        _fetch(SILERO_URL, tmp)
        tmp.rename(p)
    return ort.InferenceSession(str(p), providers=["CPUExecutionProvider"])


def probs(x: np.ndarray) -> np.ndarray:
    """Speech probability per 32 ms frame (Silero v5 streaming interface)."""
    sess = _session()
    state = np.zeros((2, 1, 128), dtype=np.float32)
    ctx = np.zeros(64, dtype=np.float32)
    sr = np.array(SR, dtype=np.int64)
    n = len(x) // FRAME
    out = np.zeros(n, dtype=np.float32)
    for i in range(n):
        chunk = x[i * FRAME : (i + 1) * FRAME]
        p, state = sess.run(None, {"input": np.concatenate([ctx, chunk])[None], "state": state, "sr": sr})
        out[i] = p[0, 0]
        ctx = chunk[-64:]
    return out


def span(pr: np.ndarray, a: float, b: float, on: float = 0.5, off: float = 0.35,
         min_speech: float = 0.1, merge_gap: float = 0.15) -> tuple[float, float] | None:
    """First speech start and last speech end inside [a, b] seconds, or None."""
    fs = FRAME / SR
    i0, i1 = max(0, int(a / fs)), min(len(pr), int(np.ceil(b / fs)))
    segs: list[list[float]] = []
    active, start = False, 0
    for i in range(i0, i1):
        if not active and pr[i] >= on:
            active, start = True, i
        elif active and pr[i] < off:
            active = False
            segs.append([start * fs, i * fs])
    if active:
        segs.append([start * fs, i1 * fs])
    merged: list[list[float]] = []
    for s in segs:
        if merged and s[0] - merged[-1][1] < merge_gap:
            merged[-1][1] = s[1]
        else:
            merged.append(s)
    merged = [s for s in merged if s[1] - s[0] >= min_speech]
    if not merged:
        return None
    return round(max(a, merged[0][0]), 3), round(min(b, merged[-1][1]), 3)


def line_windows(lines: list[dict], total: float, pad: float = 0.25) -> dict[int, tuple[float, float]]:
    """Where to look for each line's Japanese voice: its subtitle slot +-pad, but never
    into a neighbouring subtitle."""
    lines = sorted(lines, key=lambda l: l["start"])
    out = {}
    for k, ln in enumerate(lines):
        prev_end = lines[k - 1]["end"] if k else 0.0
        next_start = lines[k + 1]["start"] if k + 1 < len(lines) else total
        out[ln["id"]] = (max(ln["start"] - pad, prev_end), min(ln["end"] + pad, next_start))
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--audio", required=True)
    ap.add_argument("--windows")
    ap.add_argument("--probs", action="store_true", help="write per-frame speech probabilities (.npy) to --out")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()
    pr = probs(load16k(args.audio))
    if args.probs:
        np.save(args.out, pr)
        return
    wins = json.loads(Path(args.windows).read_text())
    Path(args.out).write_text(json.dumps({str(w["id"]): span(pr, w["a"], w["b"]) for w in wins}))


if __name__ == "__main__":
    main()

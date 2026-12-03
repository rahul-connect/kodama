"""Stand-in for the Colab GPU worker (engine/colab/colab_worker.py), for tests on any machine.

Reads a <clip>_job.zip and writes a <clip>_results.zip in the real format (report.json,
chunks/*.flac, vocals.flac; packed by the real engine/colab/pack_results.py). Instead of
separation + IndexTTS2 it puts a short tone ("fake TTS") on the quieted original audio at each
dubbed line's place, so a test can tell the dub track from the original.

    python fake_worker.py <job.zip> <out dir>
"""

from __future__ import annotations

import json
import sys
import tempfile
import zipfile
from pathlib import Path

import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "colab"))
from pack_results import pack  # noqa: E402  (the real packer)

SR = 44100
TONE_HZ = 330.0


def fake_tts(seconds: float) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    env = np.minimum(1.0, np.minimum(t, t[::-1]) / 0.02)  # 20 ms fades
    return (0.3 * env * np.sin(2 * np.pi * TONE_HZ * t)).astype(np.float32)


def run(job_zip: Path, out_dir: Path) -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="fake_worker_"))
    with zipfile.ZipFile(job_zip) as z:
        z.extractall(tmp)
    meta = json.loads((tmp / "job" / "lines.json").read_text())
    audio, sr = sf.read(tmp / "job" / "clip_audio.flac", dtype="float32", always_2d=True)
    assert sr == SR, sr
    mix = audio * 0.25  # "background"
    lines = []
    for ln in meta["lines"]:
        ln = dict(ln)
        if not ln["skip"]:
            start = ln.get("jp_start", ln["start"])
            n = min(ln["target"], ln["end"] - start)
            a = int(start * SR)
            tone = fake_tts(n)[: max(0, len(mix) - a)]
            mix[a:a + len(tone)] += tone[:, None]
            ln.update(placed={"start": round(start, 3), "len": round(n, 3)}, gen_len=round(n, 3),
                      target_len=round(n, 3), stretch=1.0)
        lines.append(ln)
    res = tmp / "results"
    (res / "chunks").mkdir(parents=True)
    sf.write(res / "chunks" / "chunk_000.flac", np.clip(mix, -1, 1), SR, subtype="PCM_16")
    sf.write(res / "vocals.flac", audio, SR, subtype="PCM_16")
    dur = len(audio) / SR
    report = {"clip_id": meta["clip_id"], "start": meta["start"], "duration": meta["duration"], "full": meta["full"],
              "partial": False, "chunks": [{"index": 0, "mix": "chunk_000.flac", "start": 0.0, "end": round(dur, 3)}],
              "chunks_total": 1, "dub_end": round(dur, 3), "lines": lines,
              "devices": {"tts": "fake TTS (test)"}, "gemini_key": False,
              "gpu": "Fake GPU", "sessions": [{"gpu": "Fake GPU", "precision": "fp32", "minutes": 6.0}]}
    (res / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=1))
    out_dir.mkdir(parents=True, exist_ok=True)
    return pack(res, out_dir)


if __name__ == "__main__":
    print(run(Path(sys.argv[1]), Path(sys.argv[2])))

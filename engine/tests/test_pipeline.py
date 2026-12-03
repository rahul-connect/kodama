"""Regression test: prepare -> fake-TTS worker -> assemble on a generated 12 s clip.

No GPU and no LLM requests: the LLM is replaced by tests/fake_llm_run.py and the Colab worker
by tests/fake_worker.py. Everything is written to a temporary data root (DUBPOC_DATA_ROOT),
so the real input/, work/, output/ and glossary/ are never touched.
Needs ffmpeg/ffprobe, and the Silero VAD model (downloaded once to ~/.cache/dubpoc/models).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

import numpy as np
import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fake_worker  # noqa: E402

CLIP_S = 12.0
SUBS = [  # (start, end, text)
    (1.0, 3.0, "Ippo, are you okay?"),
    (4.0, 6.5, "I'm fine, Takamura-san. Just tired."),
    (7.0, 9.0, "Then get back to training!"),
    (9.5, 11.0, "Huh?!"),
]
DUB = "English (AI dub)"

pytestmark = pytest.mark.skipif(not (shutil.which("ffmpeg") and shutil.which("ffprobe")), reason="needs ffmpeg")


def srt_time(t: float) -> str:
    ms = round(t * 1000)
    return f"{ms // 3600000:02d}:{ms // 60000 % 60:02d}:{ms // 1000 % 60:02d},{ms % 1000:03d}"


def make_clip(d: Path) -> Path:
    """A small MKV like a real episode: video, Japanese audio, English subtitles, chapters."""
    srt = d / "subs.srt"
    srt.write_text("".join(f"{i}\n{srt_time(a)} --> {srt_time(b)}\n{t}\n\n" for i, (a, b, t) in enumerate(SUBS, 1)))
    chap = d / "chapters.txt"
    chap.write_text(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=6000\ntitle=Part A\n"
                    "[CHAPTER]\nTIMEBASE=1/1000\nSTART=6000\nEND=12000\ntitle=Part B\n")
    video = d / "Test_Show_sample.mkv"
    subprocess.run(["ffmpeg", "-v", "error", "-y",
                    "-f", "lavfi", "-i", f"testsrc=size=320x240:rate=24:duration={CLIP_S}",
                    "-f", "lavfi", "-i", f"anoisesrc=d={CLIP_S}:c=pink:a=0.05:r=44100",
                    "-i", str(srt), "-f", "ffmetadata", "-i", str(chap),
                    "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map_chapters", "3",
                    "-c:v", "mpeg4", "-q:v", "5", "-c:a", "aac", "-ac", "2", "-c:s", "srt",
                    "-metadata:s:a:0", "language=jpn", "-metadata:s:a:0", "title=Japanese",
                    "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=English",
                    str(video)], check=True)
    return video


def run(cmd: list[str], data: Path) -> str:
    env = {k: v for k, v in os.environ.items() if k not in ("GEMINI_API_KEY", "GROQ_API_KEY")}
    env.update(DUBPOC_DATA_ROOT=str(data), DRIVE_DIR=str(data / "drive"), PYTHONUNBUFFERED="1")
    r = subprocess.run([sys.executable, *cmd], cwd=data, env=env, capture_output=True, text=True)
    assert r.returncode == 0, f"{' '.join(cmd[:2])} failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}"
    return r.stdout


def probe(path: Path) -> dict:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_chapters", "-show_format", "-of", "json",
                        str(path)], capture_output=True, text=True, check=True)
    return json.loads(r.stdout)


def decode(path: Path, stream: int) -> np.ndarray:
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-map", f"0:{stream}", "-f", "f32le", "-ac", "1",
                        "-ar", "16000", "-"], capture_output=True, check=True)
    return np.frombuffer(r.stdout, np.float32)


@pytest.fixture(scope="module")
def pipeline(tmp_path_factory):
    data = tmp_path_factory.mktemp("data")
    (data / "input").mkdir()
    video = make_clip(data / "input")
    prep = run([str(HERE / "fake_llm_run.py"), "prepare", "--full", "--video", str(video)], data)
    cid = "Test_Show_sample_full"
    job_zip = data / "output" / f"{cid}_job.zip"
    results = fake_worker.run(job_zip, data / "output")
    asm = run([str(HERE / "fake_llm_run.py"), "assemble", "--results", str(results)], data)
    return {"data": data, "video": video, "cid": cid, "job_zip": job_zip, "results": results,
            "mkv": data / "output" / f"{cid}_dubbed.mkv", "prepare_out": prep, "assemble_out": asm}


def test_job_zip(pipeline):
    with zipfile.ZipFile(pipeline["job_zip"]) as z:
        names = set(z.namelist())
        meta = json.loads(z.read("job/lines.json"))
    for f in ("colab_worker.py", "pack_results.py", "setup_runtime.sh", "clip_audio.flac", "lines.json"):
        assert f"job/{f}" in names
    assert not any(".env" in n for n in names)
    lines = meta["lines"]
    assert [l["sub_text"] for l in lines] == [t for _, _, t in SUBS]
    assert [l["skip"] for l in lines] == [False, False, False, True]
    assert all(l["character"] in ("Ippo", "Takamura") for l in lines)
    assert "fake/test-llm" in {e["provider"] for e in meta["llm_log"]}


def test_output_tracks(pipeline):
    mkv = pipeline["mkv"]
    assert mkv.exists(), pipeline["assemble_out"][-2000:]
    src, out = probe(pipeline["video"]), probe(mkv)
    by = lambda info, t: [s for s in info["streams"] if s["codec_type"] == t]  # noqa: E731
    tag = lambda s, k: s.get("tags", {}).get(k) or s.get("tags", {}).get(k.upper())  # noqa: E731

    # video copied, not re-encoded
    assert [s["codec_name"] for s in by(out, "video")] == [s["codec_name"] for s in by(src, "video")]

    # audio: AI dub first and default, then every original track unchanged
    a = by(out, "audio")
    assert len(a) == len(by(src, "audio")) + 1
    assert tag(a[0], "title") == DUB and tag(a[0], "language") == "eng" and a[0]["disposition"]["default"] == 1
    assert tag(a[1], "title") == "Japanese" and tag(a[1], "language") == "jpn" and a[1]["disposition"]["default"] == 0

    # subtitles: AI dub first and default, then the original track
    s = by(out, "subtitle")
    assert len(s) == len(by(src, "subtitle")) + 1
    assert tag(s[0], "title") == DUB and s[0]["disposition"]["default"] == 1
    assert tag(s[1], "title") == "English" and s[1]["disposition"]["default"] == 0

    # chapters kept; evaluation data attached
    assert [c["tags"]["title"] for c in out["chapters"]] == ["Part A", "Part B"]
    attached = {tag(t, "filename") for t in by(out, "attachment")}
    assert {"report.json", "vocals.flac"} <= attached

    # the dub track covers the clip and is not the original audio (the fake TTS tone is in it)
    dub, jp = decode(mkv, a[0]["index"]), decode(mkv, a[1]["index"])
    assert abs(len(dub) / 16000 - CLIP_S) < 0.5
    seg = slice(int(1.2 * 16000), int(2.8 * 16000))  # inside line 1
    assert np.sqrt(np.mean(dub[seg] ** 2)) > 3 * np.sqrt(np.mean(jp[seg] ** 2))


def test_dub_subtitles(pipeline):
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(pipeline["mkv"]), "-map", "0:s:0", "-f", "srt", "-"],
                       capture_output=True, text=True, check=True)
    for _, _, t in SUBS:
        assert t in r.stdout  # dubbed lines say what is spoken; "Huh?!" stays as the original subtitle

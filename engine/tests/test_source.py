"""M6b: works with any video. Source detection (tracks, spoken language, subtitle kinds, the plan), English-only
videos blocked, other-language subtitles translated (timing kept, "English (AI)" track), no subtitles → transcribed,
subtitles-only MKVs, the chosen audio track, and the API (`POST /v1/source`, `mode`, `audio_track`).
Small generated clips only; no model runs (the spoken language, transcription and LLM are stand-ins)."""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

import pytest

import fake_worker
from test_pipeline import CLIP_S, SUBS, decode, probe, srt_time

from kodama_engine import source

HERE = Path(__file__).resolve().parent
pytestmark = pytest.mark.skipif(not (shutil.which("ffmpeg") and shutil.which("ffprobe")), reason="needs ffmpeg")
JA = ["イッポ、大丈夫か？", "大丈夫です、鷹村さん。ちょっと疲れただけです。", "じゃあトレーニングに戻れ！", "えっ？！"]


def make(d: Path, name: str, audio: list[str | None], subs: list[tuple[str | None, list[str]]]) -> Path:
    """An MKV with one audio track per entry of `audio` (its language tag, or None) and one text subtitle track per
    entry of `subs` ((tag, texts)); the timing is test_pipeline's SUBS."""
    d.mkdir(parents=True, exist_ok=True)
    cmd = ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc=size=160x120:rate=12:duration={CLIP_S}"]
    for k, _ in enumerate(audio):
        cmd += ["-f", "lavfi", "-i", f"sine=f={300 + 100 * k}:d={CLIP_S}:r=44100"]
    for k, (_, texts) in enumerate(subs):
        p = d / f"{name}_{k}.srt"
        p.write_text("".join(f"{i}\n{srt_time(a)} --> {srt_time(b)}\n{t}\n\n"
                             for i, ((a, b, _), t) in enumerate(zip(SUBS, texts), 1)))
        cmd += ["-i", str(p)]
    cmd += ["-map", "0:v"] + [x for k in range(len(audio)) for x in ("-map", f"{k + 1}:a")]
    cmd += [x for k in range(len(subs)) for x in ("-map", f"{len(audio) + 1 + k}:s")]
    cmd += ["-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt"]
    for k, tag in enumerate(audio):
        if tag:
            cmd += [f"-metadata:s:a:{k}", f"language={tag}"]
    for k, (tag, _) in enumerate(subs):
        cmd += [f"-metadata:s:s:{k}", f"language={tag or 'und'}"]
    out = d / f"{name}.mkv"
    subprocess.run([*cmd, str(out)], check=True)
    return out


def run(cmd: list[str], data: Path, spoken: str | None = None, ok: bool = True) -> str:
    env = {k: v for k, v in os.environ.items() if k not in ("GEMINI_API_KEY", "GROQ_API_KEY", "FAKE_SPOKEN")}
    env.update(KODAMA_DATA_ROOT=str(data), DRIVE_DIR=str(data / "drive"), PYTHONUNBUFFERED="1")
    if spoken:
        env["FAKE_SPOKEN"] = spoken
    r = subprocess.run([sys.executable, str(HERE / "fake_llm_run.py"), *cmd], cwd=data, env=env, capture_output=True,
                       text=True)
    assert (r.returncode == 0) == ok, f"{cmd[0]}:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}"
    return r.stdout + r.stderr


def tracks(mkv: Path) -> list[tuple[str, str | None, str | None, bool]]:
    return [(s["codec_type"], s.get("tags", {}).get("language"), s.get("tags", {}).get("title"),
             bool(s.get("disposition", {}).get("default"))) for s in probe(mkv)["streams"] if s["codec_type"] != "attachment"]


def subtitle_text(mkv: Path, n: int) -> str:
    return subprocess.run(["ffmpeg", "-v", "error", "-i", str(mkv), "-map", f"0:s:{n}", "-f", "srt", "-"],
                          capture_output=True, text=True, check=True).stdout


@pytest.fixture
def data(tmp_path, monkeypatch):
    d = tmp_path / "data"
    (d / "input").mkdir(parents=True)
    monkeypatch.setenv("KODAMA_DATA_ROOT", str(d))
    monkeypatch.setattr(source, "SPEECH", lambda x: [(0.0, len(x) / source.SR)])  # the test audio is noise: all "speech"
    return d


# ------------------------------------------------------------------ detection and plan
def test_text_language():
    assert source.text_language("Ippo, are you okay? I'm fine. Then get back to the training!") == "en"
    assert source.text_language(" ".join(JA)) == "ja"
    assert source.text_language("¿Qué pasa? No lo sé, pero es para los dos.") == "es"
    assert source.text_language("안녕하세요 반갑습니다") == "ko"
    assert source.text_language("") is None


A = lambda i, lang, default=False: {"index": i, "language": lang, "tag": None, "detected": lang, "title": None,  # noqa: E731
                                    "default": default}
T = lambda i, lang, kind="text", title=None: {"index": i, "language": lang, "tag": None, "kind": kind,  # noqa: E731
                                              "codec": "ass" if kind == "text" else "hdmv_pgs_subtitle", "title": title}


@pytest.mark.parametrize("audio,subs,mode,summary,can_dub,can_sub", [
    ([A(1, "ja")], [T(2, "en")], "subtitles", "Japanese audio · English subtitles", True, False),
    ([A(1, "ja")], [T(2, "ja")], "translate", "Japanese audio · Japanese subtitles — they will be translated to English",
     True, True),
    ([A(1, "ja")], [], "transcribe", "Japanese audio · no subtitles — English will be made from the speech", True, True),
    ([A(1, "ko")], [T(2, None, "image")], "transcribe",
     "Korean audio · image subtitles only (they cannot be read) — English will be made from the speech", True, True),
    ([A(1, "en")], [], "english", "English audio · no English subtitles", False, True),
    ([A(1, "en")], [T(2, "en")], "english", "English audio · English subtitles", False, False),
    ([A(1, "en", True), A(2, "ja")], [T(3, "en")], "subtitles",
     "Dubbing: Japanese (track 2) → English · English subtitles · Other audio kept: English", True, False),
])
def test_plan(audio, subs, mode, summary, can_dub, can_sub):
    p = source.plan(audio, subs)
    assert (p["mode"], p["summary"], p["can_dub"], p["can_subtitle"]) == (mode, summary, can_dub, can_sub)
    if mode == "english":
        assert p["reason"].startswith("This video is already spoken in English")
    if mode == "transcribe":
        assert "quality may be lower" in p["note"]
    if len(audio) == 2:
        assert p["audio_track"] == 2  # dubbed from the Japanese track; the English one is kept


def test_plan_prefers_the_dialogue_track():
    p = source.plan([A(1, "ja")], [T(2, "en", title="Signs & Songs"), T(3, "en", title="Full Dialogue")])
    assert p["sub_track"] == 3


def test_probe_detects_untagged_and_mistagged_audio(data, monkeypatch):
    v = make(data / "input", "mixed", ["eng", None], [("eng", JA)])  # tagged English but speaks Japanese; untagged
    said = iter(["ja", "ja"])
    monkeypatch.setattr(source, "DETECT", lambda x: next(said))
    p = source.probe(v)
    assert [(a["index"], a["language"], a["tag"], a["detected"]) for a in p["audio"]] == [(1, "ja", "eng", "ja"), (2, "ja", None, "ja")]
    assert p["subtitles"][0]["language"] == "ja" and p["subtitles"][0]["kind"] == "text"  # the text wins over the tag
    assert p["plan"]["mode"] == "translate" and p["plan"]["sub_track"] == 3
    monkeypatch.setattr(source, "DETECT", lambda x: pytest.fail("cached: no second detection"))
    assert source.probe(v) == p


def test_probe_classifies_image_subtitles(data, monkeypatch):
    v = make(data / "input", "img", ["jpn"], [])
    real = source._ffprobe

    def with_pgs(video):
        info = real(video)
        info["streams"].append({"index": 2, "codec_type": "subtitle", "codec_name": "hdmv_pgs_subtitle",
                                "tags": {"language": "eng"}})
        return info

    monkeypatch.setattr(source, "_ffprobe", with_pgs)
    monkeypatch.setattr(source, "DETECT", lambda x: None)
    p = source.probe(v)
    assert p["subtitles"] == [{"index": 2, "language": "en", "tag": "eng", "kind": "image", "codec": "hdmv_pgs_subtitle",
                               "title": None, "forced": False}]
    assert p["plan"]["mode"] == "transcribe" and "image subtitles" in p["plan"]["summary"]


# ------------------------------------------------------------------ the dub paths (prepare → fake GPU → assemble)
def dub(data: Path, video: Path, *extra: str, spoken: str | None = None) -> tuple[dict, Path]:
    run(["prepare", "--full", "--video", str(video), *extra], data, spoken)
    cid = f"{video.stem}_full"
    meta = json.loads((data / "output" / f"{cid}_job.zip").exists() and
                      zipfile.ZipFile(data / "output" / f"{cid}_job.zip").read("job/lines.json"))
    results = fake_worker.run(data / "output" / f"{cid}_job.zip", data / "output")
    run(["assemble", "--results", str(results)], data)
    return meta, data / "output" / f"{cid}_dubbed.mkv"


def test_japanese_subtitles_are_translated_with_their_timing(data):
    v = make(data / "input", "Show_jasubs", ["jpn"], [("jpn", JA)])
    meta, mkv = dub(data, v)
    assert meta["source_info"]["mode"] == "translated" and meta["source_info"]["language"] == "ja"
    lines = meta["lines"]
    assert lines and all(l["sub_text"].startswith("EN ") for l in lines)
    assert [round(l["start"], 1) for l in lines][:2] == [1.0, 4.0]  # the subtitle timing is kept
    t = tracks(mkv)
    assert ("audio", "eng", "English (AI dub)", True) in t
    assert [x for x in t if x[0] == "subtitle"] == [("subtitle", "eng", "English (AI dub)", True),
                                                   ("subtitle", "eng", "English (AI)", False),
                                                   ("subtitle", "jpn", None, False)]
    ai = subtitle_text(mkv, 1)
    assert "EN 1: 大丈夫です" in ai
    assert re.search(r"00:00:04,0\d\d --> 00:00:06,5\d\d", ai)  # the subtitle timing (+ the container's start offset)
    assert "イッポ" in subtitle_text(mkv, 2)  # the original Japanese track is kept as it was


def test_no_subtitles_are_transcribed(data):
    v = make(data / "input", "Show_nosubs", ["jpn"], [])
    meta, mkv = dub(data, v)
    assert meta["source_info"]["mode"] == "transcribed" and "quality may be lower" in meta["source_info"]["note"]
    assert meta["lines"] and all(l["sub_text"].startswith("EN ") and "こんにちは" in l["sub_text"] for l in meta["lines"])
    assert [x[2] for x in tracks(mkv) if x[0] == "subtitle"] == ["English (AI dub)", "English (AI)"]


def test_english_only_audio_is_not_dubbed(data):
    v = make(data / "input", "Show_en", ["eng"], [])
    out = run(["prepare", "--full", "--video", str(v)], data, spoken="en", ok=False)
    assert "ALREADY_ENGLISH: This video is already spoken in English" in out
    assert not (data / "output" / "Show_en_full_job.zip").exists()


def test_second_audio_track_dubbed_and_english_kept(data):
    v = make(data / "input", "Show_dual", ["eng", "jpn"], [("eng", ["Ippo, are you okay?", "I'm fine, Takamura-san.",
                                                                    "Then get back to training!", "Huh?!"])])
    out = run(["prepare", "--full", "--video", str(v)], data)
    assert "Dubbing: Japanese (track 2) → English · English subtitles · Other audio kept: English" in out
    meta = json.loads((data / "work" / "clips" / "Show_dual_full" / "job_meta.json").read_text())
    assert meta["audio_track"] == 2 and meta["source_info"]["mode"] == "subtitles"
    # the clip audio is the Japanese track (400 Hz), not the English one (300 Hz)
    import numpy as np

    x = decode(data / "work" / "clips" / "Show_dual_full" / "job" / "clip_audio.flac", 0)[:16000]
    f = np.argmax(np.abs(np.fft.rfft(x))) * 16000 / len(x)
    assert abs(f - 400) < 20


def test_audio_track_option_overrides_the_plan(data):
    v = make(data / "input", "Show_pick", ["jpn", "jpn"], [("eng", ["a b c the you", "x the", "the and", "the"])])
    run(["prepare", "--full", "--video", str(v), "--audio-track", "2"], data)
    meta = json.loads((data / "work" / "clips" / "Show_pick_full" / "job_meta.json").read_text())
    assert meta["audio_track"] == 2


def test_subtitles_only_keeps_every_original_track(data):
    v = make(data / "input", "Show_subs", ["jpn"], [("jpn", JA)])
    out = run(["prepare", "--full", "--video", str(v), "--subtitles-only"], data)
    mkv = data / "output" / "Show_subs_full_subtitled.mkv"
    assert "Wrote output/Show_subs_full_subtitled.mkv" in out and mkv.exists()
    t = tracks(mkv)
    assert t[0][0] == "video" and t[1:] == [("audio", "jpn", None, True), ("subtitle", "eng", "English (AI)", True),
                                            ("subtitle", "jpn", None, False)]
    assert not any(t[0] == "audio" and t[2] == "English (AI dub)" for t in tracks(mkv))
    assert "EN 0: イッポ" in subtitle_text(mkv, 0)
    assert not (data / "output" / "Show_subs_full_job.zip").exists()  # no GPU job
    v2 = make(data / "input", "Show_ensubs", ["jpn"], [("eng", ["Ippo, are you okay?", "I'm fine.", "Get back!", "Huh"])])
    out = run(["prepare", "--full", "--video", str(v2), "--subtitles-only"], data, ok=False)
    assert "ALREADY_SUBTITLED" in out


def test_subtitles_only_for_english_speech(data):
    v = make(data / "input", "Show_ensp", ["eng"], [])
    run(["prepare", "--full", "--video", str(v), "--subtitles-only"], data, spoken="en")
    mkv = data / "output" / "Show_ensp_full_subtitled.mkv"
    assert "こんにちは" in subtitle_text(mkv, 0)  # English speech is only transcribed, not translated
    assert [t[2] for t in tracks(mkv) if t[0] == "subtitle"] == ["English (AI)"]


# ------------------------------------------------------------------ API
def test_source_api_and_a_subtitles_only_job(tmp_path, monkeypatch):
    from aiohttp.test_utils import TestClient, TestServer

    from kodama_engine import server
    from kodama_engine.core import runner as runner_mod
    from kodama_engine.core import service

    data = tmp_path / "data"
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "appdata"))
    monkeypatch.setenv("KODAMA_DATA_ROOT", str(data))
    monkeypatch.setenv("KODAMA_STEP_RUNNER", str(HERE / "fake_llm_run.py"))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    for m in (runner_mod, service, server):
        monkeypatch.setattr(m, "DATA_ROOT", data)
    monkeypatch.setattr(source, "DETECT", lambda x: None)
    v = make(data / "input", "Api_show", ["jpn"], [("jpn", JA)])
    H = {"Authorization": "Bearer t"}

    async def go():
        c = TestClient(TestServer(server.make_app(server.Engine("t"))))
        await c.start_server()
        try:
            r = await c.post("/v1/source", headers=H, json={"file": str(v)})
            assert r.status == 200
            p = await r.json()
            assert p["plan"]["mode"] == "translate" and p["plan"]["can_subtitle"]
            assert [a["language"] for a in p["audio"]] == ["ja"]
            r = await c.post("/v1/source", headers=H, json={"file": str(data / "nope.mkv")})
            assert r.status == 400 and (await r.json())["error"]["code"] == "video_missing"
            txt = data / "input" / "notes.txt"
            txt.write_text("hello")
            r = await c.post("/v1/source", headers=H, json={"file": str(txt)})
            assert r.status == 400 and (await r.json())["error"]["code"] == "not_a_video"
            r = await c.post("/v1/jobs", headers=H, json={"files": [str(v)], "output_dir": str(tmp_path / "out"),
                                                          "options": {"mode": "dub_and_more"}})
            assert r.status == 400
            r = await c.post("/v1/jobs", headers=H, json={"files": [str(v)], "output_dir": str(tmp_path / "out"),
                                                          "options": {"mode": "subtitles", "gpu": "colab"}})
            j = (await r.json())["jobs"][0]
            assert j["gpu_provider"] == "manual" and j["options"]["mode"] == "subtitles"
            await c.post(f"/v1/jobs/{j['id']}/start", headers=H)
            for _ in range(600):
                j = await (await c.get(f"/v1/jobs/{j['id']}", headers=H)).json()
                if j["state"] in ("done", "failed") and not j["running"]:
                    break
                await asyncio.sleep(0.1)
            assert j["state"] == "done", j["error"]
            assert j["output"].endswith("Api_show [EN subs].mkv") and Path(j["output"]).exists()
            assert j["source"] == {"mode": "translated", "language": "ja", "note": None}
        finally:
            await c.close()

    asyncio.run(go())


def test_english_only_job_fails_with_a_plain_reason(tmp_path, monkeypatch):
    from kodama_engine.core import runner as runner_mod
    from kodama_engine.core.states import State
    from kodama_engine.core.store import Store

    data = tmp_path / "data"
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "appdata"))
    monkeypatch.setenv("KODAMA_DATA_ROOT", str(data))
    monkeypatch.setenv("KODAMA_STEP_RUNNER", str(HERE / "fake_llm_run.py"))
    monkeypatch.setenv("FAKE_SPOKEN", "en")
    monkeypatch.setattr(runner_mod, "DATA_ROOT", data)
    v = make(data / "input", "Eng_show", ["eng"], [])
    store = Store()
    j = store.create(str(v), {"full": True, "evaluate": False}, None, "manual", runner_mod.clip_id_for(str(v), {"full": True}))
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    assert j.state == State.FAILED and j.error["code"] == "already_english"
    assert j.error["message"].startswith("This video is already spoken in English")

"""Fixes from the M6b test: small length differences, retry from GPU results, short series titles, the series
glossary in machine translation, why Gemini was not used."""

from __future__ import annotations

import json
import wave
from pathlib import Path

import numpy as np
import pytest
from test_series import lib_env  # noqa: F401

from kodama_engine import assemble, characters, glossary, llm, source
from kodama_engine.core import service
from kodama_engine.core.states import State as S
from kodama_engine.core.store import Store


def _wav(path: Path, seconds: float, value: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(44100)
        w.writeframes(np.full(round(seconds * 44100) * 2, value, np.int16).tobytes())


def _frames(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as w:
        return np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, 2)


@pytest.mark.parametrize("dub_s, original_s", [(8.6, 10.0), (8.6, 9.0), (11.5, 10.0)])
def test_small_length_differences_are_filled_or_cut(tmp_path, dub_s, original_s, capsys):
    """j_f816de: the audio stream ended 1.38 s before the video. Up to 5 s: filled with the original audio
    (then silence where that ends too) or cut; the clip length is exact either way."""
    _wav(tmp_path / "chunks" / "c0.wav", dub_s, 1000)
    _wav(tmp_path / "orig.wav", original_s, 7)
    out = assemble.build_track(tmp_path, {"duration": 10.0, "chunks": [{"index": 0, "mix": "c0.wav"}]},
                               tmp_path / "orig.wav")
    f = _frames(out)
    assert len(f) == 441000
    assert (f[: round(min(dub_s, 10) * 44100) - 10] == 1000).all()
    if dub_s < 10:
        tail = f[round(dub_s * 44100) + 10:]
        assert (tail[: round((original_s - dub_s) * 44100) - 20] == 7).all()  # the original audio
        assert (f[round(original_s * 44100) + 10:] == 0).all()  # silence after it
        assert "shorter than the clip" in capsys.readouterr().out
    else:
        assert "longer than the clip" in capsys.readouterr().out


def test_a_big_length_difference_still_fails_clearly(tmp_path):
    _wav(tmp_path / "chunks" / "c0.wav", 3.0, 1000)
    _wav(tmp_path / "orig.wav", 10.0, 7)
    with pytest.raises(SystemExit, match="more than 5s apart, so a chunk is probably missing"):
        assemble.build_track(tmp_path, {"duration": 10.0, "chunks": [{"index": 0, "mix": "c0.wav"}]},
                             tmp_path / "orig.wav")


def test_a_job_that_failed_in_assemble_starts_again_from_its_gpu_results(home, tmp_path):
    st = Store()
    (tmp_path / "v.mkv").write_bytes(b"")  # the video is still there (a missing one never starts)
    j = st.create(str(tmp_path / "v.mkv"), {"full": True}, None, "colab", "v_full")
    for to in (S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING):
        st.transition(j.id, to)
    zp = tmp_path / "v_full_results.zip"
    zp.write_bytes(b"PK")
    st.update(j.id, progress={"results_zip": str(zp)})
    st.transition(j.id, S.FAILED, "assemble_failed")
    assert service.ready_to_start(st, st.get(j.id)).state == S.ASSEMBLING  # no new GPU run

    (tmp_path / "w.mkv").write_bytes(b"")
    k = st.create(str(tmp_path / "w.mkv"), {"full": True}, None, "colab", "w_full")
    st.transition(k.id, S.PREPARING)
    st.transition(k.id, S.FAILED, "prepare_failed")
    assert service.ready_to_start(st, st.get(k.id)).state == S.QUEUED  # anything else: from the start


def test_short_series_titles_join_the_known_series(lib_env):  # noqa: F811
    (lib_env["glossary"] / "hajime-no-ippo.json").write_text(
        json.dumps({"series": "Hajime no Ippo", "names": {}, "extracted": []}))
    for st in ["Ippo_Rising02_nosubs_test", "Ippo_S03E02_jasubs_test", "Ippo - 12 (1080p)"]:
        assert glossary.series_for(st) == "Hajime no Ippo", st
    assert glossary.series_for("No_Game_No_Life_01") == "No Game No Life"
    assert glossary.series_for("Po_01") == "Po"  # too short to be a title of its own


def test_machine_translation_uses_the_series_spellings(tmp_path, monkeypatch):
    names = ["Dempsey", "Ippo", "Kamogawa", "Makunouchi", "Shimabukuro"]
    fix = glossary.fix_spellings
    assert fix("The Dempshi Roll was broken; Shima‑bukuro remembered.", names) == \
        "The Dempsey Roll was broken; Shimabukuro remembered."
    assert fix("Kamogawa-san and Makanouchi-kun!", names) == "Kamogawa-san and Makunouchi-kun!"
    assert fix("dempsey, Demand, Shimano, Sending, Ippo-chan", names) == "dempsey, Demand, Shimano, Sending, Ippo-chan"

    seen = {}

    def ask(step, items, render, schema, **kw):
        seen["prompt"] = render(items)
        return schema(lines=[{"id": t["id"], "english": "Dempshi Roll! Shima-bukuro!"} for t in items]), "gemini-x"

    monkeypatch.setattr(llm, "ask", ask)
    got = source.translate([{"id": 0, "text": "デンプシーロール！島袋！"}], "ja", tmp_path, names)
    assert "Names in this series (write them exactly like this): Dempsey, Ippo" in seen["prompt"]
    assert got == {0: "Dempsey Roll! Shimabukuro!"}


def test_the_speaker_warning_says_why_gemini_was_not_used(monkeypatch):
    class Err(Exception):
        def __init__(self, code: int, msg: str):
            super().__init__(msg)
            self.code = code

    monkeypatch.setenv("GEMINI_API_KEY", "x")
    monkeypatch.setattr(llm, "GEMINI_FAIL", {})
    llm.GEMINI_FAIL["gemini-a"] = llm.why_failed(Err(429, "RESOURCE_EXHAUSTED"))
    llm.GEMINI_FAIL["gemini-b"] = llm.why_failed(Err(503, "UNAVAILABLE"))
    why = llm.gemini_reason()
    assert why == "gemini-a over its quota (429 RESOURCE_EXHAUSTED); gemini-b overloaded at Google (503 UNAVAILABLE)"
    w = characters.check([{"character": "unknown"}] * 24, "groq/openai/gpt-oss-120b", why)["warning"]
    assert w["message"] == "Speakers couldn't be named for 24 of 24 lines."  # plain words; the why is in details
    assert w["details"] == ("24 of 24 lines without a speaker (guessed by groq/openai/gpt-oss-120b, "
                            f"because Gemini could not answer: {why}); 0 named by the subtitles.")
    monkeypatch.delenv("GEMINI_API_KEY")
    monkeypatch.setattr(llm, "DATA_ROOT", Path("/nonexistent"))
    assert llm.gemini_reason() == "there is no Gemini key"

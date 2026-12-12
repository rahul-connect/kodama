"""Speakers named by the subtitle file (ASS "Name"), the speaker check that never fails silently, voice
references made only of clean lines confirmed by audio, and the /lines fields that show both (docs/API.md)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pysubs2
from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import characters, server, subtitles
from kodama_engine.paths import COLAB_DIR
from kodama_engine.providers import gpu as gpus


def test_ass_names_are_the_speakers(tmp_path: Path):
    ssa = pysubs2.SSAFile()
    for k, (name, text) in enumerate([("Takamura", "Who did it?"), ("ANN", "A right from the challenger!"),
                                      ("Ann", "He suddenly revives!"), ("KIMURA", "He snapped?"),
                                      ("", "No name here."), ("Sign", "TOKYO"), ("Aoki/Kimura", "-Dumbass!\\N-Like it matters.")]):
        ssa.append(pysubs2.SSAEvent(start=k * 2000, end=k * 2000 + 1500, text=text, name=name))
    p = tmp_path / "s.ass"
    ssa.save(str(p))
    lines, _ = subtitles.load_clean_lines(p, 0, 20)
    assert [(ln["sub_text"], ln.get("sub_speaker")) for ln in lines] == [
        ("Who did it?", "Takamura"), ("A right from the challenger!", "Announcer"), ("He suddenly revives!", "Announcer"),
        ("He snapped?", "Kimura"), ("No name here.", None), ("Dumbass!", "Aoki"), ("Like it matters.", "Kimura")]
    assert subtitles.speaker_name("MC") == "MC" and subtitles.speaker_name("Default") is None
    assert subtitles.speaker_names("Aoki/Kimura", 1) == []  # two names on one line: not a speaker


def test_attribution_uses_the_subtitle_names_without_asking(tmp_path: Path, monkeypatch):
    from kodama_engine import llm

    def no_llm(*a, **k):
        raise AssertionError("no LLM request when the subtitles name every speaker")

    monkeypatch.setattr(llm, "ask", no_llm)
    lines = [{"id": 1, "start": 0, "end": 1, "sub_text": "Who?", "sub_speaker": "Itagaki"},
             {"id": 2, "start": 1, "end": 2, "sub_text": "Go!", "sub_speaker": "Announcer"}]
    assert characters.pending(lines, ([], []), "S", {}, tmp_path) == 0
    assert characters.attribute(lines, ([], []), "S", {}, tmp_path) == "subtitles"
    assert [(ln["character"], ln["character_confidence"]) for ln in lines] == [("Itagaki", "subtitles"), ("Announcer", "subtitles")]
    chk = characters.check(lines, "subtitles")
    assert chk["source"] == "subtitles" and chk["warning"] is None

    # some lines named: the LLM is asked about the rest, the subtitle names still win
    def some_llm(step, items, render, schema, **kw):
        assert '"speaker": "Itagaki"' in render(items) and "labelled by the subtitle file" in render(items)
        return schema(lines=[{"id": 1, "character": "Ippo", "confidence": "high"},
                             {"id": 2, "character": "Aoki", "confidence": "high"}]), "gemini-x"

    monkeypatch.setattr(llm, "ask", some_llm)
    lines = [{"id": 1, "start": 0, "end": 1, "sub_text": "Who?", "sub_speaker": "Itagaki"},
             {"id": 2, "start": 1, "end": 2, "sub_text": "Go!"}]
    assert characters.attribute(lines, ([], []), "S", {}, tmp_path) == "gemini-x"
    assert [ln["character"] for ln in lines] == ["Itagaki", "Aoki"]
    assert characters.check(lines, "gemini-x")["source"] == "subtitles + language model"


def test_speaker_check_warns_instead_of_failing_silently():
    def ls(*chars):
        return [{"id": i, "character": c} for i, c in enumerate(chars, 1)]

    w = characters.check(ls(*["unknown"] * 5), "failed: grouping by voice only")
    assert w["source"] == "none" and w["warning"]["message"].startswith("Speakers couldn't be named")
    # the New Challenger 24 case: Gemini out of quota, a fallback model guessed "Announcer" / "unknown"
    w = characters.check(ls(*(["unknown"] * 10 + ["Announcer"] * 30)), "groq/openai/gpt-oss-120b")
    assert w["warning"]["message"] == "Speakers couldn't be named for 10 of 40 lines."  # plain words
    assert "Fix → Wrong voice" in w["warning"]["action"]
    assert "guessed by groq/openai/gpt-oss-120b" in w["warning"]["details"]  # the technical words
    w = characters.check(ls(*(["Announcer"] * 12 + ["Ippo"] * 2)), "groq/x")
    assert "12 of 14 lines were given to one speaker (Announcer)" in w["warning"]["message"]
    assert "Refine" not in str(w)
    assert characters.check(ls(*(["Ippo"] * 6 + ["Aoki"] * 6 + ["Kimura"] * 2)), "gemini-x")["warning"] is None


def test_voice_reference_only_clean_lines_confirmed_by_audio():
    sys.path.insert(0, str(COLAB_DIR))
    import character_bank as cb

    rng = np.random.default_rng(1)
    va, vb = rng.normal(size=16), rng.normal(size=16)
    clean = {"dur": 2.5, "level_db": -20.0, "snr_db": 20.0, "floor_db": 30.0, "tilt_db": 0.0}
    noisy = {**clean, "floor_db": 8.0}  # music left in the separated voice
    lines, feats, embs = [], {}, {}
    for i in range(1, 6):  # Ippo: 5 lines, line 5 sounds like Aoki
        lines.append({"id": i, "character": "Ippo", "sub_text": "Okay.", "character_confidence": "subtitles"})
        feats[i], embs[i] = clean, (vb if i == 5 else va) + rng.normal(scale=0.05, size=16)
    for i in range(6, 10):  # Aoki: 4 lines
        lines.append({"id": i, "character": "Aoki", "sub_text": "Sure.", "character_confidence": "subtitles"})
        feats[i], embs[i] = clean, vb + rng.normal(scale=0.05, size=16)
    for i in range(10, 13):  # Kimura: music under every line
        lines.append({"id": i, "character": "Kimura", "sub_text": "Hm.", "character_confidence": "subtitles"})
        feats[i], embs[i] = noisy, rng.normal(size=16)
    lines.append({"id": 13, "character": "Itagaki", "sub_text": "Eh.", "character_confidence": "subtitles"})
    feats[13], embs[13] = {**clean, "dur": 1.2}, rng.normal(size=16)
    info, _ = cb.build(lines, feats, embs)
    by = {c["name"]: c for c in info}
    assert by["Ippo"]["bank_lines"] and 5 not in by["Ippo"]["bank_lines"] and 5 in by["Ippo"]["excluded_other_voice"]
    assert by["Ippo"]["bank_warning"] is None
    assert by["Aoki"]["bank_lines"] and set(by["Aoki"]["bank_lines"]) <= {6, 7, 8, 9}
    assert by["Kimura"]["bank_lines"] == [] and "music or noise" in by["Kimura"]["bank_warning"]
    assert by["Itagaki"]["bank_lines"] == [] and "only 1.2 s of speech" in by["Itagaki"]["bank_warning"]


def test_lines_show_speakers_voices_and_newly_prepared_speakers(api):  # noqa: F811
    data = api["data"]
    prov = FakeRemote("colab", [["setup", "dubbing", "done"]])
    api["monkeypatch"].setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "colab", "evaluate": False}})
            jid = (await r.json())["jobs"][0]["id"]
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            got = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            assert got["speakers"]["source"] and "warning" in got["speakers"] and isinstance(got["voices"], list)
            assert not any(x.get("pending") for x in got["lines"])

            # the clip is prepared again and the speakers are now known: pending until the re-dub
            clip = data / "work" / "clips" / j["clip_id"]
            jp = clip / "job" / "lines.json"
            meta = json.loads(jp.read_text())
            first = next(x for x in meta["lines"] if not x.get("skip"))
            first["character"] = "Itagaki"
            meta["speakers"] = {"source": "subtitles", "model": None, "unknown": 0, "from_subtitles": 1, "warning": None}
            jp.write_text(json.dumps(meta))
            rp = clip / "results" / "report.json"
            rep = json.loads(rp.read_text())
            rep["speakers"] = [{"name": "Itagaki", "type": "character", "lines": [first["id"]], "bank": None,
                                "warning": "no good voice reference: only 1.0 s of speech; its lines keep their own clip as the voice"}]
            rp.write_text(json.dumps(rep))
            got = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            row = next(x for x in got["lines"] if x["id"] == first["id"])
            # v1.0.5: a name is a label (the voice comes from the line's own audio): nothing to re-dub
            assert row["character"] == row["label"] == "Itagaki" and "pending" not in row
            assert got["characters"][0] == "Itagaki"
            assert got["speakers"] == {"source": "subtitles", "model": None, "unknown": 0, "from_subtitles": 1, "warning": None,
                                       "named_again": None}
            assert got["voices"] == [{"character": "Itagaki", "lines": 1, "reference": None,  # plain words (M8b)
                                      "warning": "Only 1 s of this voice was found, so its lines keep their own clip as the voice."}]

            # an older job without a speaker check: judged from its lines
            meta.pop("speakers")
            for x in meta["lines"]:
                x["character"] = "unknown"
            jp.write_text(json.dumps(meta))
            rep.pop("speakers")
            for x in rep["lines"]:
                x["character"] = "unknown"
            rp.write_text(json.dumps(rep))
            got = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            assert got["speakers"]["warning"]["message"].startswith("Speakers couldn't be named for")
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())

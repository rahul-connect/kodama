"""M6: one series across seasons (file name, aliases, LLM guess, glossary merge) and the series voice library
(clean clips per character across episodes, references, rename / merge / pick, shipping to a job, cleanup) and
their API (docs/API.md "Series", "Voice library")."""

from __future__ import annotations

import io
import json
import sys
from datetime import timedelta
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf
from test_api import H, TOKEN, client, run  # noqa: F401

from kodama_engine import glossary, server
from kodama_engine.core import series as seriesmod
from kodama_engine.core import voicelib
from kodama_engine.paths import COLAB_DIR

SR = 16000
VOICES = {"Takamura": 140.0, "Ippo": 260.0, "Aoki": 520.0, "Announcer": 900.0}


@pytest.fixture
def lib_env(tmp_path, monkeypatch, home):
    gdir = tmp_path / "glossary"
    gdir.mkdir()
    monkeypatch.setattr(glossary, "GLOSSARY_DIR", gdir)
    monkeypatch.setattr(voicelib, "EMBED", fake_embed)
    seriesmod._GUESSES.clear()
    return {"glossary": gdir, "tmp": tmp_path}


def fake_embed(w: np.ndarray) -> np.ndarray | None:
    """A 'voice' = where its pitch is: band energies of the spectrum (no ONNX model in tests)."""
    if len(w) < 0.5 * SR:
        return None
    sp = np.abs(np.fft.rfft(w)) ** 2
    f = np.fft.rfftfreq(len(w), 1 / SR)
    e = np.array([sp[(f >= a) & (f < a * 1.25)].sum() for a in np.geomspace(100, 2000, 24)])
    e = np.sqrt(e)
    return e / (np.linalg.norm(e) + 1e-9)


def voice(f0: float, seconds: float) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    gate = ((t % 0.2) < 0.15).astype(np.float32)  # syllables with quiet instants between them
    return (0.3 * np.sin(2 * np.pi * f0 * t) * gate).astype(np.float32)


def make_clip(root: Path, cid: str, stem: str, lines: list[tuple[str, float]], start: float = 0.0) -> Path:
    """A dubbed clip as the Mac keeps it: job/lines.json, job/clip_audio.flac, results/report.json + vocals.flac."""
    cdir = root / cid
    (cdir / "job").mkdir(parents=True)
    (cdir / "results").mkdir()
    t, parts, meta_lines, rep_lines = 0.5, [np.zeros(int(0.5 * SR), np.float32)], [], []
    for i, (ch, secs) in enumerate(lines, 1):
        parts += [voice(VOICES[ch], secs), np.zeros(int(0.5 * SR), np.float32)]
        meta_lines.append({"id": i, "character": ch, "sub_text": f"{ch} line {i}.", "skip": False,
                           "character_confidence": "subtitles"})
        rep_lines.append({"id": i, "character": ch, "start": t, "end": t + secs, "place": t, "place_end": t + secs,
                          "sub_text": f"{ch} line {i}.", "skip": False})
        t += secs + 0.5
    v = np.concatenate(parts)
    rng = np.random.default_rng(0)
    sf.write(cdir / "results" / "vocals.flac", v, SR, subtype="PCM_16")
    sf.write(cdir / "job" / "clip_audio.flac", v + rng.normal(scale=0.003, size=len(v)).astype(np.float32), SR, subtype="PCM_16")
    (cdir / "job" / "lines.json").write_text(json.dumps({"clip_id": cid, "stem": stem, "start": start, "lines": meta_lines}))
    (cdir / "results" / "report.json").write_text(json.dumps({"clip_id": cid, "lines": rep_lines}))
    return cdir


# ------------------------------------------------------------------ series
def test_one_series_across_seasons(lib_env):
    g = lib_env["glossary"]
    (g / "hajime-no-ippo.json").write_text(json.dumps({"series": "Hajime no Ippo", "names": {}, "extracted": []}))
    for st in ["Hajime_no_Ippo_sample", "Hajime_no_Ippo_New_Challenger_24", "Hajime_no_Ippo_Rising_02",
               "Hajime_no_Ippo_S03E02", "[Grp] Hajime no Ippo - 05 (1080p)"]:
        assert glossary.series_for(st) == "Hajime no Ippo", st
        assert glossary.path_for(st) == g / "hajime-no-ippo.json"
    assert glossary.series_for("Naruto_01") == "Naruto"  # a new series

    # the user says a differently named file belongs to it: remembered as an alias
    assert glossary.use_series("Fighting_Spirit_03", "hajime no ippo") == "Hajime no Ippo"
    assert glossary.load_series("Hajime no Ippo")["aliases"] == ["Fighting Spirit"]
    assert glossary.series_for("Fighting_Spirit_07") == "Hajime no Ippo"
    # ...or starts a new one, even if the name begins like a known series
    assert glossary.use_series("Hajime_no_Ippo_Movie_01", "Ippo Movie") == "Ippo Movie"
    assert glossary.series_for("Hajime_no_Ippo_Movie_02") == "Ippo Movie"
    assert glossary.series_for("Hajime_no_Ippo_Rising_03") == "Hajime no Ippo"


def test_glossary_merge_keeps_the_better_tested_spelling():
    dst = {"series": "Hajime no Ippo", "extracted": ["a"], "stammers": {"x": "y"},
           "names": {"Aoki": {"tts": "Aohki", "status": "respelled", "checked": "2026-12-03"},
                     "Ippo": {"tts": "Ippoh", "status": "user"},
                     "Takamura": {"tts": "Takamura", "status": "unverified"}}}
    src = {"series": "Hajime no Ippo New Challenger", "extracted": ["b"],
           "names": {"Aoki": {"tts": "Aoki", "status": "unverified"}, "Ippo": {"tts": "Ipo", "status": "ok", "votes": {}},
                     "Takamura": {"tts": "Takamura", "status": "ok", "votes": {"Takamura": [3, 3]}},
                     "Itagaki": {"tts": "Itagaki", "status": "unverified"}}}
    m = glossary.merge(src, dst)
    assert {n: e["tts"] for n, e in m["names"].items()} == {"Aoki": "Aohki", "Ippo": "Ippoh", "Takamura": "Takamura",
                                                            "Itagaki": "Itagaki"}
    assert m["names"]["Takamura"]["status"] == "ok"  # checked beats unverified
    assert m["extracted"] == ["a", "b"] and m["stammers"] == {"x": "y"}
    assert m["aliases"] == ["Hajime no Ippo New Challenger"]


def test_an_empty_or_missing_glossary_folder_works(tmp_path, monkeypatch):
    """glossary/ holds the user's own files (gitignored): a fresh clone has only its README, a release build none."""
    for gdir in (tmp_path / "empty", tmp_path / "missing"):
        if gdir.name == "empty":
            gdir.mkdir()
            (gdir / "README.md").write_text("Your own glossaries go here.")
        monkeypatch.setattr(glossary, "GLOSSARY_DIR", gdir)
        assert glossary.known_series() == []
        assert glossary.series_for("Hajime_no_Ippo_S03E02") == "Hajime no Ippo"  # a new series, from the name
        g = glossary.load("Hajime_no_Ippo_S03E02")
        assert g["names"] == {} and g["extracted"] == []
        p = glossary.save("Hajime_no_Ippo_S03E02", g)
        assert p.parent == gdir and p.exists()
        assert [s["name"] for s in glossary.known_series()] == [g["series"]]


def test_guess_file_name_then_llm(lib_env, monkeypatch):
    assert seriesmod.guess("/v/Hajime_no_Ippo_Rising_02.mkv")["source"] == "file name"  # nothing known yet
    (lib_env["glossary"] / "hajime-no-ippo.json").write_text(json.dumps({"series": "Hajime no Ippo", "names": {}}))
    got = seriesmod.guess("/v/Hajime_no_Ippo_Rising_02.mkv")
    assert got == {"series": {"id": "s_hajime-no-ippo", "name": "Hajime no Ippo"}, "source": "known", "new": False,
                   "from_file": "Hajime no Ippo Rising", "known": [{"id": "s_hajime-no-ippo", "name": "Hajime no Ippo"}]}
    asked = []

    def ask(step, items, render, schema, **kw):
        asked.append(render(items))
        return schema(series="Hajime no Ippo", known=True), "gemini-x"

    monkeypatch.setattr(seriesmod, "ASK", ask)
    got = seriesmod.guess("/v/Fighting_Spirit_12.mkv")
    assert got["series"]["name"] == "Hajime no Ippo" and got["source"] == "language model" and not got["new"]
    assert "Known series: Hajime no Ippo" in asked[0]
    seriesmod.guess("/v/Fighting_Spirit_13.mkv")
    assert len(asked) == 1  # cached per name

    def fail(*a, **k):
        raise RuntimeError("no provider answered")

    monkeypatch.setattr(seriesmod, "ASK", fail)
    got = seriesmod.guess("/v/Naruto_01.mkv")
    assert got["series"]["name"] == "Naruto" and got["source"] == "file name" and got["new"]


# ------------------------------------------------------------------ voice library
def test_library_collects_clean_lines_and_helps_a_short_character(lib_env):
    clips = lib_env["tmp"] / "clips"
    # episode 1: Takamura speaks a lot; episode 2: only 1.3 s of him
    ep1 = make_clip(clips, "Ippo_full", "Hajime_no_Ippo_sample",
                    [("Takamura", 2.5), ("Ippo", 2.0), ("Takamura", 2.4), ("Ippo", 2.2), ("Takamura", 2.2),
                     ("Ippo", 2.0), ("Aoki", 1.0)])
    ep2 = make_clip(clips, "NC24_0145", "Hajime_no_Ippo_New_Challenger_24",
                    [("Takamura", 1.3), ("Ippo", 2.0), ("Aoki", 2.0), ("Ippo", 2.1), ("Aoki", 2.0), ("Aoki", 2.1)], start=105)
    added = voicelib.add_clip(ep1, "Hajime no Ippo")
    assert added["Takamura"] == pytest.approx(7.1, abs=0.05) and added["Ippo"] > 6
    assert voicelib.add_clip(ep1, "Hajime no Ippo") == {}  # the same lines again: nothing new
    voicelib.add_clip(ep2, "Hajime no Ippo")
    v = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}
    t = v["Takamura"]
    assert t["episodes"] == 2 and t["reference"]["quality"] == "good" and t["reference"]["auto"]
    assert t["reference"]["seconds"] >= 6 and t["warning"] is None
    assert all(c["full_rate"] is False for c in t["candidates"])  # cut from the 16 kHz voice on the Mac
    assert t["candidates"][0]["score"] == 1.0 and t["candidates"][0]["in_reference"]
    assert v["Aoki"]["reference"]["quality"] == "good"

    # the job of a new episode takes the references along
    job = lib_env["tmp"] / "job"
    job.mkdir()
    assert voicelib.ship("Hajime no Ippo", job) == 3
    idx = json.loads((job / "library" / "index.json").read_text())
    tk = idx["characters"]["Takamura"]
    assert tk["file"] == "takamura.wav" and 6 <= tk["seconds"] <= 10.5 and len(tk["centroid"]) == 24
    assert sf.info(job / "library" / "takamura.wav").samplerate == 44100
    assert voicelib.ship("Nothing Here", job) == 0 and not (job / "library").exists()

    # the GPU worker: Takamura has 1.3 s of his own clean speech -> the library reference
    sys.path.insert(0, str(COLAB_DIR))
    import colab_worker as w

    voicelib.ship("Hajime no Ippo", job)
    lib = w.load_library(job)
    assert w.library_char(lib, "takamura")[0] == "Takamura"
    # an unnamed voice that clearly sounds like Ippo is named after him
    lines = [{"id": 1, "voice_of": "unknown", "character": "unknown", "place": 0.0, "place_end": 2.0},
             {"id": 2, "voice_of": "unknown", "character": "unknown", "place": 0.0, "place_end": 2.0}]
    embs = {1: fake_embed(voice(VOICES["Ippo"], 2.0)), 2: fake_embed(voice(1700.0, 2.0))}
    w.name_by_library(lines, embs, lib)
    assert lines[0]["character"] == "Ippo" and lines[0]["character_confidence"] == "voice library"
    assert lines[1]["character"] == "unknown"


def test_library_rename_merge_pick_and_cleanup(lib_env):
    ep = make_clip(lib_env["tmp"] / "clips", "Ippo_1330", "Hajime_no_Ippo_sample",
                   [("Ippo", 2.0), ("Announcer", 2.2), ("Ippo", 2.1), ("Announcer", 2.0), ("Ippo", 2.0), ("Announcer", 2.1)])
    voicelib.add_clip(ep, "Hajime no Ippo")
    voicelib.rename("Hajime no Ippo", "Announcer", "Commentator")
    v = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}
    assert v["Commentator"]["aliases"] == ["Announcer"]
    assert voicelib.canonical(voicelib.load("Hajime no Ippo"), "announcer") == "Commentator"  # later dubs saying "Announcer"
    with pytest.raises(ValueError):
        voicelib.rename("Hajime no Ippo", "Commentator", "Ippo")
    with pytest.raises(voicelib.NotFound):
        voicelib.rename("Hajime no Ippo", "Nobody", "X")

    one = v["Ippo"]["candidates"][-1]["id"]
    voicelib.set_reference("Hajime no Ippo", "Ippo", [one])
    ip = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Ippo"]
    assert ip["reference"]["clips"] == [one] and not ip["reference"]["auto"] and ip["reference"]["quality"] == "none"
    with pytest.raises(voicelib.NotFound):
        voicelib.set_reference("Hajime no Ippo", "Ippo", ["c_nope"])
    voicelib.set_reference("Hajime no Ippo", "Ippo", None)
    assert {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Ippo"]["reference"]["auto"]

    voicelib.merge("Hajime no Ippo", "Commentator", "Ippo")
    v = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}
    assert list(v) == ["Ippo"] and v["Ippo"]["clips"] == 6 and set(v["Ippo"]["aliases"]) == {"Announcer", "Commentator"}

    # cleanup: 6 weeks unused -> deleted, unless kept
    lib = voicelib.load("Hajime no Ippo")
    assert voicelib.expires_at(lib) is not None and voicelib.size_bytes("Hajime no Ippo") > 0
    later = voicelib.now() + timedelta(days=43)
    voicelib.set_keep("Hajime no Ippo", True)
    assert voicelib.expires_at(voicelib.load("Hajime no Ippo")) is None
    assert voicelib.cleanup(later) == []
    voicelib.set_keep("Hajime no Ippo", False)
    assert voicelib.cleanup(voicelib.now() + timedelta(days=41)) == []
    assert voicelib.cleanup(later) == ["Hajime no Ippo"] and not voicelib.exists("Hajime no Ippo")


def test_series_and_voices_api(lib_env):
    (lib_env["glossary"] / "hajime-no-ippo.json").write_text(json.dumps(
        {"series": "Hajime no Ippo", "aliases": ["Hajime no Ippo New Challenger"], "extracted": [],
         "names": {"Aoki": {"tts": "Aohki", "status": "respelled"}, "Ippo": {"tts": "Ippo", "status": "ok"}}}))
    ep = make_clip(lib_env["tmp"] / "clips", "Ippo_1330", "Hajime_no_Ippo_sample",
                   [("Ippo", 2.0), ("Aoki", 2.2), ("Ippo", 2.1), ("Aoki", 2.0), ("Ippo", 2.0), ("Aoki", 2.1)])
    voicelib.add_clip(ep, "Hajime no Ippo")
    sid = "/v1/series/s_hajime-no-ippo"

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            got = (await (await c.get("/v1/series", headers=H)).json())["series"]
            assert [s["id"] for s in got] == ["s_hajime-no-ippo"]
            s = got[0]
            assert s["names"] == 2 and s["characters"] == 2 and s["size_bytes"] > 0 and s["keep"] is False
            assert s["aliases"] == ["Hajime no Ippo New Challenger"] and s["last_used"] and s["expires_at"]
            r = await c.post("/v1/series/guess", headers=H, json={"file": "/v/Hajime_no_Ippo_S03E02.mkv"})
            assert (await r.json())["series"]["id"] == "s_hajime-no-ippo"
            r = await c.patch(sid, headers=H, json={"keep": True})
            assert (await r.json())["keep"] is True and (await r.json())["expires_at"] is None

            v = await (await c.get(f"{sid}/voices", headers=H)).json()
            assert v["series"] == {"id": "s_hajime-no-ippo", "name": "Hajime no Ippo"}
            ippo = next(x for x in v["characters"] if x["name"] == "Ippo")
            r = await c.get(f"{sid}/voices/Ippo/sample", headers=H)
            assert r.status == 200 and r.content_type == "audio/wav"
            x, sr = sf.read(io.BytesIO(await r.read()))
            assert sr == 44100 and len(x) / sr <= 10.5
            r = await c.get(f"{sid}/clips/{ippo['candidates'][0]['id']}/audio", headers=H)
            assert r.status == 200 and r.content_type == "audio/wav"

            r = await c.patch(f"{sid}/voices", headers=H, json={"rename": {"from": "Aoki", "to": "Aoki Masaru"}})
            assert any(x["name"] == "Aoki Masaru" for x in (await r.json())["characters"])
            r = await c.patch(f"{sid}/voices", headers=H, json={"reference": {"character": "Ippo", "clips": ["c_x"]}})
            assert r.status == 404 and (await r.json())["error"]["code"] == "clip_not_found"
            r = await c.patch(f"{sid}/voices", headers=H, json={"merge": {"from": "Nobody", "into": "Ippo"}})
            assert r.status == 404 and (await r.json())["error"]["code"] == "character_not_found"
            r = await c.patch(f"{sid}/voices", headers=H, json={"rename": {"from": "Ippo"}, "merge": {}})
            assert r.status == 400
            r = await c.get("/v1/series/s_nope/voices", headers=H)
            assert r.status == 404 and (await r.json())["error"]["code"] == "series_not_found"

            n = await (await c.get(f"{sid}/names", headers=H)).json()
            assert n["names"] == [{"name": "Aoki", "say": "Aohki", "set_by": "auto"}, {"name": "Ippo", "say": "Ippo", "set_by": "auto"}]
            r = await c.patch(f"{sid}/names", headers=H, json={"names": [{"name": "Ippo", "say": "Ee-po"}]})
            assert (await r.json())["names"][1] == {"name": "Ippo", "say": "Ee-po", "set_by": "you"}
            r = await c.patch(f"{sid}/names", headers=H, json={"names": [{"name": "Zed", "say": "Zed"}]})
            assert r.status == 400

            r = await c.delete(sid, headers=H)
            assert (await r.json())["deleted_bytes"] > 0
            got = (await (await c.get("/v1/series", headers=H)).json())["series"]
            assert got[0]["size_bytes"] == 0 and got[0]["characters"] == 0 and got[0]["names"] == 2  # names stay
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


def test_job_option_series_goes_to_prepare():
    from kodama_engine.core import runner
    from kodama_engine.core.store import Job

    j = Job.__new__(Job)
    j.file, j.options = "/v/Fighting_Spirit_03.mkv", {"full": True, "series": "Hajime no Ippo"}
    assert runner.prepare_args(j)[-2:] == ["--series", "Hajime no Ippo"]


def test_a_wrongly_guessed_series_merges_into_the_right_one(lib_env):
    """M7a clean-up: "Ippo" (a bad series guess) folds into "Hajime no Ippo": clips move, same names join."""
    clips = lib_env["tmp"] / "clips"
    ep1 = make_clip(clips, "Ippo_full", "Hajime_no_Ippo_sample", [("Ippo", 2.0), ("Takamura", 2.4), ("Ippo", 2.2)])
    ep2 = make_clip(clips, "S03E02_full", "Ippo_S03E02", [("Ippo", 2.1), ("Aoki", 2.0)], start=60)
    voicelib.add_clip(ep1, "Hajime no Ippo")
    voicelib.add_clip(ep2, "Ippo")
    voicelib.merge_series("Ippo", "Hajime no Ippo")
    assert not voicelib.exists("Ippo")
    lib = voicelib.load("Hajime no Ippo")
    assert set(lib["characters"]) == {"Ippo", "Takamura", "Aoki"}
    assert {x["episode"] for x in lib["characters"]["Ippo"]["clips"]} == {"Ippo_full", "S03E02_full"}
    d = voicelib.lib_dir("Hajime no Ippo")
    assert all((d / x["file"]).exists() for c in lib["characters"].values() for x in c["clips"])


def test_rename_character_for_the_series_shows_everywhere(lib_env, monkeypatch):
    """v1 final, Fix → Wrong voice → Rename character: series-wide, also a character with no saved voice yet."""
    from types import SimpleNamespace

    from kodama_engine.core import review, service

    monkeypatch.setattr(review, "series", lambda j: {"id": "s_x", "name": "Hajime no Ippo"})
    voicelib.rename("Hajime no Ippo", "Announcer", "Opponent's coach", create=True)  # no clips of him yet
    show = service._series_names(SimpleNamespace(options={}))
    assert show("Announcer") == "Opponent's coach" and show("announcer") == "Opponent's coach"
    assert show("Ippo") == "Ippo" and show(None) is None
    with pytest.raises(voicelib.NotFound):
        voicelib.rename("Hajime no Ippo", "Nobody", "X")  # without create: still 404

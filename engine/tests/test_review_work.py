"""Watch & review follow-ups (docs/API.md "Watch & review follow-ups"): a suggested fix for every possible problem,
"Keep the original" only with a reason, the voice-bank re-dub, given voices for characters with too little speech,
and the review work saved in the job database (fixes, marks, drafts) across an engine restart."""

from __future__ import annotations

import json
import sys

import numpy as np
import pytest

from kodama_engine import server
from kodama_engine.core import service, voicelib
from kodama_engine.core.states import State
from kodama_engine.paths import COLAB_DIR
from test_dub_quality import ep  # noqa: F401
from test_m7e import TOKEN, H, api, eng, working_job  # noqa: F401
from test_m7e_ask import two_episodes
from test_series import VOICES, fake_embed, lib_env, voice  # noqa: F401

sys.path.insert(0, str(COLAB_DIR))
import colab_worker as w  # noqa: E402

ROW = {"sub_text": "Get up, Ippo!", "skip": False, "character": "Kamogawa"}


# ------------------------------------------------------------------ one fix per problem
def test_every_possible_problem_gets_a_fix():
    fix = lambda checks, **kw: service.suggest_fix(checks, {**ROW, **kw})  # noqa: E731
    v = fix(["voice_mismatch"])
    assert v == {"kind": "redub_voice", "label": "Re-dub in Kamogawa's voice", "fields": {"new_take": True, "voice_bank": True}}
    assert fix(["wrong_voice?"], character="unknown")["label"] == "Re-dub in the character's voice"
    for c in ("no_voice", "wrong_words", "too_long", "too_short", "length", "timing"):
        assert fix([c])["kind"] == "redub_more_time", c
    for c in ("shortened", "name_lost", "question_lost"):
        assert fix([c])["kind"] == "redub_new_text", c
    assert fix(["japanese_left"])["kind"] == "lower_original"
    assert fix(["flat_emotion"])["kind"] == "redub_emotion"
    assert all("reason" not in fix([c]) for c in ("voice_mismatch", "no_voice", "japanese_left"))


def test_keep_the_original_only_when_it_is_honestly_best():
    # several people at once
    k = service.suggest_fix(["wrong_words"], ROW, overlap=True)
    assert k["kind"] == "keep_original" and k["fields"] == {"skip": True}
    assert k["reason"] == "Several people speak at once, which can't be copied well."
    # automatic retakes already failed on a time problem
    k = service.suggest_fix(["no_voice"], {**ROW, "retakes": 2})
    assert k["kind"] == "keep_original" and k["reason"].startswith("Automatic retakes already tried")
    # a retake doesn't fix the words or the voice: those still get their own fix
    assert service.suggest_fix(["shortened"], {**ROW, "retakes": 2})["kind"] == "redub_new_text"
    assert service.suggest_fix(["voice_mismatch"], {**ROW, "retakes": 2})["kind"] == "redub_voice"


def test_overlapping_speakers():
    rows = [{"id": 1, "start": 0.0, "end": 2.0, "skip": False, "character": "Ippo"},
            {"id": 2, "start": 1.5, "end": 3.0, "skip": False, "character": "Aoki"},  # 0.5 s over Ippo
            {"id": 3, "start": 2.9, "end": 4.0, "skip": False, "character": "Kimura"},  # only 0.1 s
            {"id": 4, "start": 5.0, "end": 6.0, "skip": False, "character": "Ippo"},
            {"id": 5, "start": 5.2, "end": 6.0, "skip": False, "character": "Ippo"}]  # the same speaker
    assert service.overlapping(rows) == {1, 2}


def test_a_line_spoken_over_another_says_why_it_keeps_the_original(ep):  # noqa: F811
    d = service.DATA_ROOT / "work" / "clips" / ep.clip_id
    meta = json.loads((d / "job" / "lines.json").read_text())
    rep = json.loads((d / "results" / "report.json").read_text())
    for x in (meta["lines"][3], rep["lines"][3]):  # line 4 starts inside line 3, another speaker
        x.update(start=6.4, end=7.4, character="Taichi")
    rep["lines"][3]["checks_failed"] = ["wrong_words"]
    (d / "job" / "lines.json").write_text(json.dumps(meta))
    (d / "results" / "report.json").write_text(json.dumps(rep))
    rows = {r["id"]: r for r in service.lines(ep)["lines"]}
    assert rows[4]["suggested_fix"]["kind"] == "keep_original" and rows[4]["suggested_fix"]["reason"].startswith("Several")
    assert rows[3]["suggested_fix"]["kind"] == "keep_original"  # spoken over line 4 as well
    assert rows[2]["suggested_fix"]["kind"] == "redub_new_text"  # alone: its words are the problem


def test_redub_in_the_characters_voice_is_a_take_fix(ep):  # noqa: F811
    out = {r["id"]: r for r in service.patch_lines(ep, [{"id": 4, "new_take": True, "voice_bank": True}])["lines"]}
    assert out[4]["pending"] and out[4]["take"]["voice_bank"] is True and out[4]["take"]["new_take"] is True
    rule = next(r for r in json.loads(service._overrides_path(ep).read_text())["lines"] if r["id"] == 4)
    assert rule["force_bank"] is True
    out = {r["id"]: r for r in service.patch_lines(ep, [{"id": 4, "voice_bank": None}])["lines"]}
    assert "voice_bank" not in (out[4]["take"] or {})
    with pytest.raises(service.BadRequest):
        service.patch_lines(ep, [{"id": 4, "voice_bank": "yes"}])
    assert "force_bank" in w.TAKE_KEYS  # enters the line's cache key only when set
    assert w.take_fix({"id": 1}) == {} and w.take_fix({"force_bank": True}) == {"force_bank": True}


def test_the_worker_uses_the_characters_bank_for_a_voice_bank_fix(tmp_path):
    (tmp_path / "voices").mkdir()
    import soundfile as sf

    sf.write(tmp_path / "voices" / "01_Kamogawa.wav", np.zeros(16000, np.float32), 16000)
    speakers = [{"name": "Kamogawa", "type": "character", "bank": {"file": "voices/01_Kamogawa.wav"}}]
    lines = [{"id": 1, "skip": False, "character": "Kamogawa", "force_bank": True, "spk_ref": "own.wav"},
             {"id": 2, "skip": False, "character": "Kamogawa", "spk_ref": "own2.wav"}]
    assert w.force_banks(lines, speakers, tmp_path) == 1
    assert lines[0]["spk_bank"] == "voices/01_Kamogawa.wav" and lines[0]["spk_ref"].endswith("01_Kamogawa.wav")
    assert lines[1]["spk_ref"] == "own2.wav"


# ------------------------------------------------------------------ given voices
def test_a_short_character_gets_the_closest_voice_of_the_series_else_a_built_in_one(tmp_path, monkeypatch):
    job = tmp_path / "job"
    (job / "library").mkdir(parents=True)
    import soundfile as sf

    for n in ("aoki", "ippo"):
        sf.write(job / "library" / f"{n}.wav", np.zeros(16000, np.float32), 16000)
    lib = {"characters": {"Aoki": {"file": "aoki.wav", "centroid": list(fake_embed(voice(VOICES["Aoki"], 2.0)))},
                          "Ippo": {"file": "ippo.wav", "centroid": list(fake_embed(voice(VOICES["Ippo"], 2.0)))}}}
    embs = {7: fake_embed(voice(VOICES["Aoki"] * 1.02, 1.5))}
    src, path, sim = w.borrow_voice("Referee", [7], embs, lib, job)
    assert src == "library:Aoki" and path.name == "aoki.wav" and sim > w.BORROW_LIB_SIM
    # nobody in the library sounds close: the closest built-in voice
    bdir = tmp_path / "examples"
    bdir.mkdir()
    for n in ("voice_01.wav", "voice_02.wav"):
        sf.write(bdir / n, np.zeros(16000, np.float32), 16000)
    monkeypatch.setattr(w, "BUILTIN_DIR", bdir)
    monkeypatch.setattr(w, "BUILTIN_EMBS", {"voice_01.wav": fake_embed(voice(1500.0, 2.0)),
                                            "voice_02.wav": fake_embed(voice(140.0, 2.0))})
    src, path, _ = w.borrow_voice("Announcer", [8], {8: fake_embed(voice(1550.0, 1.5))}, lib, job)
    assert src == "builtin:voice_01.wav" and path == bdir / "voice_01.wav"
    assert w.borrow_voice("Nobody", [9], {9: None}, lib, job) is None


def test_given_voices_are_one_grey_line_and_remembered_for_the_series(lib_env, tmp_path):  # noqa: F811
    report = {"speakers": [
        {"name": "Kamogawa", "type": "character", "lines": [1], "bank": {"source": "clip", "lines": [1], "seconds": 7.0}},
        {"name": "Yagi", "type": "character", "lines": [2], "bank": {"source": "borrowed", "borrowed_from": "library:Takamura",
                                                                     "seconds": 8.0, "lines": []}},
        {"name": "Referee", "type": "character", "lines": [3], "bank": {"source": "borrowed",
                                                                        "borrowed_from": "builtin:voice_02.wav", "lines": []}}]}
    rows = [{"character": n, "skip": False} for n in ("Kamogawa", "Yagi", "Referee")]
    vs = {v["character"]: v for v in service.voices_info(report, rows)}
    assert "borrowed" not in vs["Kamogawa"] and vs["Yagi"]["warning"] is None
    assert vs["Yagi"]["borrowed"] == {"from": "library", "name": "Takamura", "label": "Takamura's voice from this series"}
    assert vs["Referee"]["borrowed"]["from"] == "builtin" and vs["Referee"]["reference"]["source"] == "borrowed"
    note = service.voices_note(list(vs.values()))
    assert note == {"message": "2 minor characters had too little speech to copy, so Kodama gave them matching voices.",
                    "characters": ["Yagi", "Referee"]}
    assert service.voices_note([vs["Kamogawa"]]) is None
    assert service.voices_note([vs["Yagi"]])["message"].startswith("1 minor character had")

    # the Mac keeps the given voice for the series; the next job ships it, "I don't like this voice" changes it
    two_episodes(lib_env)
    cdir = tmp_path / "clip"
    (cdir / "results").mkdir(parents=True)
    report["speakers"][1]["bank"]["borrowed_from"] = "library:Takamura"
    (cdir / "results" / "report.json").write_text(json.dumps(report))
    assert voicelib.remember_borrowed(cdir, "Hajime no Ippo") == ["Yagi", "Referee"]
    assert voicelib.remember_borrowed(cdir, "Hajime no Ippo") == []  # already kept
    v = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}
    assert v["Yagi"]["given"] == "library:Takamura" and v["Referee"]["given"] == "builtin:voice_02.wav"
    job = tmp_path / "job"
    job.mkdir()
    voicelib.ship("Hajime no Ippo", job)
    idx = json.loads((job / "library" / "index.json").read_text())["characters"]
    assert idx["Yagi"]["borrowed"] == "library:Takamura" and idx["Yagi"]["file"] == "yagi.wav"
    assert idx["Referee"]["borrowed"] == "builtin:voice_02.wav" and idx["Referee"]["file"] is None
    # other voices to choose from: other characters of the series, not the current one
    alts = voicelib.alternatives("Hajime no Ippo", "Yagi")
    assert alts and all(a["text"] != "Takamura's voice" for a in alts)
    voicelib.set_reference("Hajime no Ippo", "Yagi", alts[0]["clips"])
    assert {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Yagi"]["given"] == f"library:{alts[0]['text'][:-8]}"
    voicelib.lock("Hajime no Ippo", "Yagi", False)  # automatic again
    assert {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Yagi"]["given"] is None


# ------------------------------------------------------------------ saved review work
FIX = {"kind": "wrong_words", "dub_text": "See you later, Haru.", "suggested": "redub_new_text"}


def test_review_work_is_saved_at_once_and_survives_an_engine_restart(eng, tmp_path):  # noqa: F811
    j = working_job(eng.store, tmp_path, State.DONE)

    async def go(c):
        r = await (await c.get(f"/v1/jobs/{j.id}/review", headers=H)).json()
        assert r == {"fixes": {}, "names": {}, "marks": [], "drafts": {}, "clarity_dismissed": False,
                     "running": None, "queued": None, "fixes_waiting": 0, "updated_at": None}
        r = await (await c.put(f"/v1/jobs/{j.id}/review", headers=H,
                               json={"fixes": {"12": FIX, "13": {"skip": True}}, "marks": [3, 17]})).json()
        assert r["fixes_waiting"] == 2 and r["marks"] == [3, 17] and r["updated_at"]
        # only the keys sent change
        r = await (await c.put(f"/v1/jobs/{j.id}/review", headers=H,
                               json={"drafts": {"21": "half-typed"}, "clarity_dismissed": True, "names": {"Haru": "Haruka"}})).json()
        assert r["fixes"]["12"] == FIX and r["drafts"] == {"21": "half-typed"} and r["fixes_waiting"] == 3
        job = await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json()
        assert job["fixes_waiting"] == 3
        assert (await c.put(f"/v1/jobs/{j.id}/review", headers=H, json={"marks": "3"})).status == 400
        assert (await c.put(f"/v1/jobs/{j.id}/review", headers=H, json={"other": 1})).status == 400
        assert (await c.put(f"/v1/jobs/{j.id}/review", headers=H, json={"drafts": {"1": 2}})).status == 400
        assert (await c.get("/v1/jobs/nope/review", headers=H)).status == 404

    api(eng, go)
    # the engine restarts: a new engine on the same job database
    eng.store.close()
    e2 = server.Engine(TOKEN)
    e2.started = []

    async def after(c):
        r = await (await c.get(f"/v1/jobs/{j.id}/review", headers=H)).json()
        assert r["fixes"] == {"12": FIX, "13": {"skip": True}} and r["marks"] == [3, 17]
        assert r["drafts"] == {"21": "half-typed"} and r["clarity_dismissed"] is True
        jobs = await (await c.get("/v1/jobs", headers=H)).json()
        assert next(x for x in jobs["jobs"] if x["id"] == j.id)["fixes_waiting"] == 3
        # removing one with ✕ = the app sends the list without it
        r = await (await c.put(f"/v1/jobs/{j.id}/review", headers=H, json={"fixes": {"12": FIX}})).json()
        assert r["fixes_waiting"] == 2

    api(e2, after)
    # applying (a re-dub) clears the fixes; marks and the dismissed offer stay
    service.applied_review_work(e2.store, j.id)
    r = service.review_work(e2.store, j.id)
    assert r["fixes"] == {} and r["names"] == {} and r["drafts"] == {} and r["fixes_waiting"] == 0
    assert r["marks"] == [3, 17] and r["clarity_dismissed"] is True
    assert r["running"]["fixes"] == {"12": FIX}  # shown as "Re-dubbing…" until the re-dub ends
    e2.store.put_review(j.id, {k: v for k, v in e2.store.review(j.id).items() if k != "running"})  # it ended
    service.save_review_work(e2.store, j.id, {"marks": [], "clarity_dismissed": False})
    assert e2.store.review(j.id) == {}  # nothing left: no row
    e2.store.put_review(j.id, {"marks": [1]})
    e2.store.delete(j.id)
    assert e2.store.review(j.id) == {}

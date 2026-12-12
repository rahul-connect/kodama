"""v1.0.5 voice accuracy: a line's voice never follows its (possibly wrong) speaker name. Its own clean original
voice first, else matching nearby lines, else a saved voice that really sounds like it, else its own clip; the dub is
checked against the line's own original; low-confidence names show as "Voice N"; older dubs can be re-voiced."""

from __future__ import annotations

import json
import sys

import numpy as np
import pytest

from kodama_engine.core import runner, service
from kodama_engine.paths import COLAB_DIR
from test_dub_quality import ep  # noqa: F401
from test_m7e import H, api, eng, working_job  # noqa: F401

sys.path.insert(0, str(COLAB_DIR))
import colab_worker as w  # noqa: E402

SR = w.SR
A = np.eye(8)[0]  # Aoki's voice
B = np.eye(8)[1]  # Bando's voice


def line(i: int, at: float, dur: float, character: str, **kw) -> dict:
    return {"id": i, "place": at, "place_end": at + dur, "start": at, "end": at + dur, "skip": False,
            "character": character, "sub_text": f"line {i}", **kw}


@pytest.fixture
def scene(tmp_path, monkeypatch):
    """60 s of clean vocals (loud) over quiet background; one noisy stretch at 40-42 s."""
    vocals = np.full((int(120 * SR), 2), 0.3, dtype=np.float32)
    bg = np.full_like(vocals, 0.01)
    bg[int(40 * SR) : int(42 * SR)] = 0.9  # music over the voice here
    res = tmp_path / "res"
    (res / "voices").mkdir(parents=True)
    for name in ("Aoki", "Bando"):
        (res / "voices" / f"{name}.wav").write_bytes(name.encode())
    banks = {"voices/Aoki.wav": A, "voices/Bando.wav": B}
    monkeypatch.setattr(w, "embed_files", lambda items, *a, **k: {it["id"]: banks[it["id"]] for it in items
                                                                  if it["id"] in banks})
    monkeypatch.setattr(w, "save", lambda p, x: p.write_bytes(np.asarray(x).tobytes()[:64]))
    monkeypatch.setattr(w, "TMP", tmp_path / "tmp")
    return vocals, bg, res


def refs(lines, scene, embs):
    vocals, bg, res = scene
    w.LINE_EMBS.clear()
    w.LINE_EMBS.update(embs)
    w.voice_refs(lines, vocals, bg, res, res, "")
    return {ln["id"]: ln for ln in lines}


def test_a_misnamed_line_keeps_its_own_voice(scene):
    _, _, res = scene
    # line 1 is Bando talking, but the name says Aoki and it carries Aoki's saved voice
    ls = [line(1, 10.0, 2.0, "Aoki", spk_bank="voices/Aoki.wav", spk_ref=str(res / "voices/Aoki.wav"),
               spk_ref_hash="aoki")]
    got = refs(ls, scene, {1: B})
    assert got[1]["voice_ref"] == "own" and "spk_ref" not in got[1] and "spk_bank" not in got[1]


def test_a_short_misnamed_line_uses_nearby_lines_of_its_own_voice_never_the_name(scene):
    _, _, res = scene
    ls = [line(1, 10.0, 0.8, "Aoki", spk_bank="voices/Aoki.wav"),  # short, misnamed: really Bando
          line(2, 30.0, 2.5, "Bando", spk_bank="voices/Bando.wav"),  # Bando, clean, same scene
          line(3, 12.0, 2.5, "Aoki", spk_bank="voices/Aoki.wav"),  # Aoki, closer, but another voice
          line(4, 95.0, 2.5, "Bando")]  # Bando, but too far away (another scene)
    got = refs(ls, scene, {1: B, 2: B, 3: A, 4: B})
    assert got[1]["voice_ref"] == "nearby" and got[1]["voice_from"] == [2]
    assert got[1]["spk_bank"].startswith("voices/nearby/") and got[1]["spk_ref_hash"]
    assert got[3]["voice_ref"] == "own" and got[2]["voice_ref"] == "own"  # long, clean: their own clips


def test_a_saved_voice_only_when_it_really_matches_and_by_sound_not_name(scene):
    ls = [line(1, 10.0, 0.8, "Aoki", spk_bank="voices/Aoki.wav"),  # short, named Aoki, sounds like Bando
          line(2, 80.0, 2.5, "Bando", spk_bank="voices/Bando.wav"),  # far: not a nearby line
          line(3, 50.0, 0.8, "Aoki", spk_bank="voices/Aoki.wav"),  # short, a voice no saved voice matches
          line(4, 40.5, 1.6, "Aoki", spk_bank="voices/Aoki.wav")]  # noisy (music): not its own reference
    C = np.eye(8)[2]
    got = refs(ls, scene, {1: B, 2: B, 3: C, 4: A})
    assert got[1]["voice_ref"] == "character" and got[1]["spk_bank"] == "voices/Bando.wav"  # the voice it sounds like
    assert got[3]["voice_ref"] == "own" and "spk_ref" not in got[3]  # nothing matches: its own clip
    assert got[4]["voice_ref"] == "character" and got[4]["spk_bank"] == "voices/Aoki.wav"


def test_a_voice_the_user_picked_stays_and_a_reference_that_failed_is_not_used_again(scene):
    _, _, res = scene
    ls = [line(1, 10.0, 2.0, "Aoki", spk_bank="voices/Aoki.wav", spk_ref=str(res / "voices/Aoki.wav"),
               spk_ref_hash="aoki", force_bank=True),
          line(2, 20.0, 0.8, "Aoki", spk_bank="voices/Aoki.wav")]
    (res / "voice_fallback.json").write_text(json.dumps({"2": w.file_hash(res / "voices/Aoki.wav")}))
    got = refs(ls, scene, {1: B, 2: A})
    assert got[1]["voice_ref"] == "chosen" and got[1]["spk_bank"] == "voices/Aoki.wav"
    assert got[2]["voice_ref"] == "own"  # Aoki's voice gave a dub that didn't sound like this line before


def test_a_dub_that_does_not_sound_like_its_own_original_is_retaken_then_flagged():
    meta = {"final_len": 1.0, "target_len": 1.0, "runon_allowed_ms": 0, "own_sim": 0.12}
    assert w.take_problems(meta, None, "Get up") == ["weak_voice_match"]
    assert w.take_score(meta, None, "Get up") > w.take_score({**meta, "own_sim": 0.8}, None, "Get up")
    assert w.take_problems({**meta, "own_sim": 0.55}, None, "Get up") == []
    assert "weak_voice_match" in service.VOICE_CHECKS  # still failing after the retakes: "Possible problem"


def test_a_noisy_yell_nothing_sounds_like_keeps_its_clip_but_must_really_match_it(scene):
    """S02E04 #4 "This is everything I've got!": a yell with crowd noise as loud as the voice (0.7 dB), no line of
    the scene nor a saved voice sounds like it (best 0.41), so its noisy own clip is the reference. The dub measured
    0.44 against that same noisy clip, passed the 0.3 check and kept a wrong voice. Now it is held to 0.6."""
    near = np.eye(8)[3] * 0.4 + np.eye(8)[4] * 0.92  # another voice, ~0.4 alike
    ls = [line(4, 40.2, 1.6, "Miyata", spk_bank="voices/Aoki.wav"),  # in the music: noisy
          line(15, 50.0, 1.6, "MC", spk_bank="voices/Bando.wav"),  # clean, but another voice
          line(3, 20.0, 1.6, "Miyata")]  # clean and long: its own clip
    got = refs(ls, scene, {4: np.eye(8)[3], 15: near, 3: A})
    assert got[4]["voice_ref"] == "own" and got[4]["ref_noisy"] is True and "spk_bank" not in got[4]
    assert got[3]["voice_ref"] == "own" and got[3]["ref_noisy"] is False
    meta = {"final_len": 1.0, "target_len": 1.0, "runon_allowed_ms": 0, "own_sim": 0.438}
    assert w.take_problems(meta, None, "This is everything") == []  # a clean own clip: 0.44 is the same voice
    assert w.take_problems({**meta, "ref_noisy": True}, None, "This is everything") == ["weak_voice_match"]
    assert w.take_problems({**meta, "ref_noisy": True, "own_sim": 0.65}, None, "This is everything") == []


def test_names_with_low_confidence_show_as_voice_n_and_no_fix_follows_a_guessed_name():
    rows = [{"id": 1, "character": "Aoki", "skip": False, "_conf": "low", "_group": "S2"},
            {"id": 2, "character": "Bando", "skip": False, "_conf": "subtitles", "_group": "Bando"},
            {"id": 3, "character": "unknown", "skip": False, "_conf": "low", "_group": "S5"},
            {"id": 4, "character": "Aoki", "skip": False, "_conf": "medium", "_group": "S2"},
            {"id": 5, "character": "Aoki", "skip": False, "_conf": "low", "_group": "S2"},
            {"id": 6, "character": "Cho", "skip": False, "_conf": "low", "named_by_user": True}]
    service.voice_labels(rows)
    assert [r["label"] for r in rows] == ["Voice 1", "Bando", "Voice 2", "Aoki", "Voice 1", "Cho"]
    fix = service.suggest_fix(["weak_voice_match"], {**rows[0], "sub_text": "x"})
    assert fix["kind"] == "redub_take" and "Aoki" not in fix["label"]


def test_a_new_name_is_only_a_label_and_older_dubs_can_be_re_voiced(ep, eng):  # noqa: F811
    d = service.DATA_ROOT / "work" / "clips" / ep.clip_id
    rep = json.loads((d / "results" / "report.json").read_text())
    for x in rep["lines"]:
        x["spk_ref"] = "own clip"
    rep["lines"][1]["spk_ref"] = "bank"  # dubbed before v1.0.5 with a voice chosen by its name
    rep["lines"][2].update(spk_ref="bank", voice_ref="character")  # a voice matched by sound: stays
    (d / "results" / "report.json").write_text(json.dumps(rep))
    out = {r["id"]: r for r in service.patch_lines(ep, [{"id": 1, "character": "Bando"}])["lines"]}
    assert out[1]["character"] == out[1]["label"] == "Bando" and "pending" not in out[1]  # nothing to re-dub
    assert service.revoice_lines(ep) == [2]

    async def go(c):
        got = await (await c.get(f"/v1/jobs/{ep.id}/revoice", headers=H)).json()
        assert got["count"] == 1 and got["line_ids"] == [2] and got["estimate"]
        r = await c.post(f"/v1/jobs/{ep.id}/revoice", headers=H)
        assert r.status == 202
        j = eng.store.get(ep.id)
        assert j.progress["revoice"] is True and j.progress["redub_lines"] == [2] and ep.id in eng.started
        assert "--keep-script" in runner.prepare_args(j)  # nothing is written anew: only the voices change
        again = await c.post(f"/v1/jobs/{ep.id}/revoice", headers=H)
        assert again.status == 409

    api(eng, go)


def test_re_dub_in_a_characters_voice_uses_their_clearest_lines_preferring_the_users_never_the_line_itself(scene):
    """v1.0.8 Fix → Wrong voice → a character: the reference comes from that character's own clean lines in this job
    (lines the user named first, then the longest), up to FORCED_MAX_S; never the fixed line; else the saved voice."""
    vocals, bg, res = scene
    speakers = [{"name": "Aoki", "bank": {"file": "voices/Aoki.wav"}}, {"name": "Bando", "bank": {"file": "voices/Bando.wav"}}]
    ls = [line(1, 10.0, 2.0, "Aoki", force_bank=True),  # the fixed line: really someone else's voice
          line(2, 20.0, 5.0, "Aoki"),  # long, clean
          line(3, 30.0, 1.5, "Aoki", character_confidence="manual"),  # named by the user: first
          line(4, 40.2, 1.5, "Aoki"),  # music over it: not clean
          line(5, 50.0, 6.0, "Bando"),  # another character
          line(6, 60.0, 2.0, "Bando", force_bank=True),  # Bando has no other clean line but 5
          line(7, 70.0, 2.0, "Chiba", force_bank=True)]  # no lines, no saved voice: left alone
    assert w.force_banks(ls, speakers, res, vocals, bg) == 2
    got = {ln["id"]: ln for ln in ls}
    assert got[1]["voice_from"] == [3, 2]  # the user's line first, then the longest; never 1 or the noisy 4
    assert got[1]["spk_bank"] == "voices/chosen/Aoki.wav" and got[1]["speaker"] == "Aoki" and got[1]["spk_ref_hash"]
    assert got[6]["voice_from"] == [5] and got[6]["spk_bank"] == "voices/chosen/Bando.wav"
    assert "spk_ref" not in got[7]
    # without the audio (or no other clean line): the character's saved voice
    ls = [line(1, 10.0, 2.0, "Aoki", force_bank=True)]
    assert w.force_banks(ls, speakers, res) == 1
    assert ls[0]["spk_bank"] == "voices/Aoki.wav" and "voice_from" not in ls[0]

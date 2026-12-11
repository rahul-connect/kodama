"""M7e part 2: Ask Kodama (fixed actions only, a proposal first, refusals, a cap on LLM calls, the best-model rule)
and character voices (other voices from the series library, keep / lock, the worker uses a chosen voice). Fakes only:
no network, no GPU, no real LLM, never the real glossary/ or app data."""
from __future__ import annotations

import asyncio
import json
import sys

import pytest

from kodama_engine import glossary, llm, server
from kodama_engine.core import ask, review, service, voicelib
from kodama_engine.core import versions as lineversions
from kodama_engine.core.states import State
from kodama_engine.paths import COLAB_DIR
from test_m7e import TOKEN, H, api, eng, working_job  # noqa: F401
from test_series import VOICES, fake_embed, lib_env, make_clip, voice  # noqa: F401

S = State

ROWS = [  # (character, start, end, sub)
    ("Ippo", 10.0, 12.0, "Sendo is strong."),
    ("Takamura", 300.0, 302.0, "Get up, Ippo!"),
    ("Takamura", 310.0, 312.5, "Hit him harder!"),
    ("Ippo", 320.0, 322.0, "I won't lose to Sendo!"),
    ("Kamogawa", 720.0, 723.0, "La la la, the song."),
    ("Kamogawa", 725.0, 728.0, "La la la, again."),
    ("Ippo", 950.0, 952.0, "After the round."),
    ("Aoki", 990.0, 992.0, "Last line."),
]


def episode(tmp_path, monkeypatch, j):
    data = tmp_path / "data"
    for mod in (service, review, lineversions):
        monkeypatch.setattr(mod, "DATA_ROOT", data)
    monkeypatch.setattr(glossary, "GLOSSARY_DIR", data / "glossary")
    d = data / "work" / "clips" / j.clip_id
    (d / "job").mkdir(parents=True)
    (d / "results").mkdir()
    rows = [{"id": i, "start": a, "end": b, "duration": b - a, "target": b - a, "sub_text": s, "dub_text": s,
             "character": c, "skip": False} for i, (c, a, b, s) in enumerate(ROWS, 1)]
    (d / "job" / "lines.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rows}))
    (d / "results" / "report.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rows}))
    return rows


class Script:
    """A fake model: one answer per request (dicts), remembering what it was shown."""

    def __init__(self, *answers):
        self.answers, self.seen, self.kw = list(answers), [], []

    def __call__(self, step, items, render, schema, **kw):
        assert step == "ask kodama"
        self.seen.append(render(items))
        self.kw.append(kw)
        a = self.answers.pop(0) if self.answers else {"reply": "", "calls": []}
        return schema.model_validate(a), "gemini-3.8-flash"


@pytest.fixture
def ep(eng, tmp_path, monkeypatch):  # noqa: F811
    j = working_job(eng.store, tmp_path, S.DONE)
    episode(tmp_path, monkeypatch, j)
    return j


def run(j, monkeypatch, script, text, **kw):
    monkeypatch.setattr(ask, "ASK", script)
    return ask.ask(j, text, estimate=lambda ids: {"lines": len(ids), "total_s": 60 * len(ids), "summary": "x"}, **kw)


def test_the_whole_video_is_understood_and_a_mood_becomes_a_redo_of_that_stretch(ep, monkeypatch):
    s = Script({"reply": "I'll redo Takamura's lines in the fight with more fire.",
                "calls": [{"tool": "redo_range", "args": {"from_s": 290, "to_s": 330, "character": "Takamura",
                                                          "emotion": "fierce, shouting"}}]})
    out = run(ep, monkeypatch, s, "Takamura sounds too calm in the fight")
    assert "Takamura: 2 lines, 5:00-5:10" in s.seen[0] and "Script:" in s.seen[0]  # the whole episode, not one moment
    [p] = out["proposal"]
    assert p["type"] == "lines" and p["lines"] == [2, 3]
    assert p["change"] == {"new_take": True, "emotion": "fierce, shouting", "stronger_emotion": True}
    assert out["estimate"]["lines"] == 2 and out["calls"] == 1 and out["refused"] is None
    assert not (service.clip_dir(ep) / "overrides.json").exists()  # a proposal only: nothing saved


def test_examples_name_song_after_a_time_and_a_voice(ep, monkeypatch):
    s = Script({"reply": "Here is what I'd change.", "calls": [
        {"tool": "set_pronunciation", "args": {"name": "Sendo", "say": "Sen-doh"}},
        {"tool": "keep_original", "args": {"from_s": 715, "to_s": 730}},
        {"tool": "redo_range", "args": {"from_s": "15:00"}},
        {"tool": "change_voice", "args": {"character": "ippo"}},
        {"tool": "run_shell", "args": {"cmd": "rm -rf /"}},  # not one of Kodama's actions: never run
    ]})
    monkeypatch.setattr(review, "names", lambda j, rows: {"names": [{"name": "Sendo", "say": "Sendo", "lines": [1, 4]}]})
    out = run(ep, monkeypatch, s, "Sendo's name is wrong; keep the song at 12:00; redo after 15:00; I don't like Ippo's voice")
    kinds = [p["type"] for p in out["proposal"]]
    assert kinds == ["name", "lines", "lines", "voice"]
    assert out["proposal"][0] == {"id": 0, "type": "name", "name": "Sendo", "say": "Sen-doh", "lines": [1, 4],
                                  "label": 'Say "Sendo" as "Sen-doh" (whole series)'}
    assert out["proposal"][1]["lines"] == [5, 6] and out["proposal"][1]["change"] == {"skip": True}
    assert out["proposal"][2]["lines"] == [7, 8] and out["proposal"][2]["change"] == {"new_take": True}
    assert out["proposal"][3]["character"] == "Ippo" and out["proposal"][3]["lines"] == [1, 4, 7]
    assert "not something Kodama can do" in out["note"]


def test_find_lines_then_act_and_a_cap_on_calls(ep, monkeypatch):
    monkeypatch.setattr(ask, "FULL_SCRIPT", 2)  # a "long" episode: the model has to look lines up
    s = Script({"reply": "", "calls": [{"tool": "find_lines", "args": {"text": "sendo"}}]},
               {"reply": "Fixed.", "calls": [{"tool": "edit_line", "args": {"line": 4, "dub_text": "I won't lose to Sendo, ever!"}}]})
    out = run(ep, monkeypatch, s, "make Ippo's Sendo line stronger")
    assert "use find_lines" in s.seen[0] and "#4 [5:20-5:22] Ippo" in s.seen[1]
    assert out["proposal"][0]["change"] == {"dub_text": "I won't lose to Sendo, ever!"} and out["calls"] == 2
    # a model that keeps looking stops at the cap, with a short note
    loop = Script(*[{"reply": "", "calls": [{"tool": "find_lines", "args": {"character": "Ippo"}}]}] * 5)
    big = run(ep, monkeypatch, loop, "check every line of the episode one by one")
    assert big["calls"] == ask.MAX_CALLS and "big request" in big["note"] and len(loop.seen) == ask.MAX_CALLS


def test_out_of_scope_is_refused_politely_with_the_closest_thing(ep, monkeypatch):
    s = Script({"reply": "", "calls": [{"tool": "refuse", "args": {
        "message": "I can't download episodes.", "suggestion": "Add the next episode's video and I'll dub it."}}]})
    out = run(ep, monkeypatch, s, "download episode 25 for me")
    assert out["refused"] == {"message": "I can't download episodes.",
                              "suggestion": "Add the next episode's video and I'll dub it."}
    assert out["proposal"] == [] and out["estimate"] is None


def test_style_change_is_a_proposal_for_this_series(ep, monkeypatch):
    s = Script({"reply": "", "calls": [{"tool": "set_style", "args": {"honorifics": "keep"}}]})
    out = run(ep, monkeypatch, s, "keep the -san and -kun")
    [p] = out["proposal"]
    assert p["type"] == "style" and p["style"]["honorifics"] == "keep" and p["lines"] == []
    assert not glossary.series_path(p["series"]).exists()  # nothing saved: only a proposal


def test_a_picked_range_and_the_best_model_rule(ep, monkeypatch):
    s = Script({"reply": "", "calls": []})
    run(ep, monkeypatch, s, "this sounds off", range_s=[300.0, 312.0], at_s=305.0)
    assert "The user picked 5:00-5:12" in s.seen[0] and "The player is at 5:05" in s.seen[0]
    assert s.kw[0]["allow_lower"] is False

    info = {"step": "ask kodama", "best": "gemini-3.8-flash", "next": {"provider": "groq", "label": "groq/x",
                                                                       "grade": "good"}}

    def busy(*a, **kw):
        raise llm.BestUnavailable(info)

    monkeypatch.setattr(ask, "ASK", busy)
    out = ask.ask(ep, "anything")
    assert out["best_unavailable"]["next"]["provider"] == "groq" and out["proposal"] == []
    assert "ask kodama" not in llm.QUALITY_STEPS  # v1 final: the whole fallback chain, like any proposal step


def test_ask_api(eng, ep, monkeypatch):  # noqa: F811
    monkeypatch.setattr(ask, "ASK", Script({"reply": "ok", "calls": [{"tool": "keep_original", "args": {"lines": [5]}}]}))

    async def go(c):
        r = await (await c.post(f"/v1/jobs/{ep.id}/ask", headers=H, json={"text": "keep line 5", "range": [700, 730]})).json()
        assert r["proposal"][0]["lines"] == [5] and r["estimate"]["total_s"] > 0
        bad = await c.post(f"/v1/jobs/{ep.id}/ask", headers=H, json={"text": "x", "range": "soon"})
        assert bad.status == 400
        empty = await c.post(f"/v1/jobs/{ep.id}/ask", headers=H, json={"text": ""})
        assert empty.status == 400
        assert eng.store.get(ep.id).state == S.DONE and not eng.started  # nothing runs

    api(eng, go)


# ---------------------------------------------------------------------- character voices
def two_episodes(lib_env):  # noqa: F811
    clips = lib_env["tmp"] / "clips"
    ep1 = make_clip(clips, "Ippo_full", "Hajime_no_Ippo_sample",
                    [("Ippo", 2.5), ("Takamura", 2.0), ("Ippo", 2.4), ("Takamura", 2.2), ("Ippo", 2.2), ("Takamura", 2.0)])
    ep2 = make_clip(clips, "NC24_0145", "Hajime_no_Ippo_New_Challenger_24",
                    [("Ippo", 2.0), ("Aoki", 2.0), ("Ippo", 2.1), ("Aoki", 2.0), ("Ippo", 2.3)], start=105)
    voicelib.add_clip(ep1, "Hajime no Ippo")
    voicelib.add_clip(ep2, "Hajime no Ippo")


def test_other_voices_lock_and_the_worker_uses_a_chosen_voice(lib_env):  # noqa: F811
    two_episodes(lib_env)
    alts = voicelib.alternatives("Hajime no Ippo", "ippo")
    assert 2 <= len(alts) <= 3
    assert all(set(a["clips"]) and a["seconds"] > 0 for a in alts)
    cur = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Ippo"]
    assert not cur["locked"] and all(set(a["clips"]) != set(cur["reference"]["clips"]) for a in alts)
    y = voicelib.clips_audio("Hajime no Ippo", "Ippo", alts[0]["clips"])
    assert 0 < len(y) <= 10.5 * voicelib.REF_SR
    with pytest.raises(voicelib.NotFound):
        voicelib.alternatives("Hajime no Ippo", "Nobody")

    # a new job without a chosen voice: Ippo has plenty of his own speech, the worker keeps his own clips
    job = lib_env["tmp"] / "job"
    job.mkdir()
    voicelib.ship("Hajime no Ippo", job)
    assert "always" not in json.loads((job / "library" / "index.json").read_text())["characters"]["Ippo"]
    # choosing an alternative = the series voice (locked); every future job uses it for all his lines
    voicelib.set_reference("Hajime no Ippo", "Ippo", alts[0]["clips"])
    assert {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Ippo"]["locked"]
    voicelib.ship("Hajime no Ippo", job)
    assert json.loads((job / "library" / "index.json").read_text())["characters"]["Ippo"]["always"] is True
    sys.path.insert(0, str(COLAB_DIR))
    import colab_worker as w

    src = (COLAB_DIR / "colab_worker.py").read_text()
    assert 'if lc and own_s >= LIB_OWN_S and not lc[1].get("always")' in src
    assert w.library_char(w.load_library(job), "Ippo")[1]["always"] is True

    # unlock → automatic again; "Keep this voice" pins what is used now
    voicelib.lock("Hajime no Ippo", "Ippo", False)
    auto = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Takamura"]
    voicelib.lock("Hajime no Ippo", "Takamura", True)
    kept = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Takamura"]
    assert kept["locked"] and kept["reference"]["clips"] == auto["reference"]["clips"]
    # a new episode adds Takamura clips: the kept voice stays the same
    ep3 = make_clip(lib_env["tmp"] / "clips3", "Rising_02", "Hajime_no_Ippo_Rising_02",
                    [("Takamura", 2.6), ("Takamura", 2.6), ("Takamura", 2.6)], start=640)
    voicelib.add_clip(ep3, "Hajime no Ippo")
    after = {c["name"]: c for c in voicelib.voices("Hajime no Ippo")}["Takamura"]
    assert after["reference"]["clips"] == kept["reference"]["clips"] and after["clips"] > kept["clips"]


def test_voices_api(lib_env, monkeypatch):  # noqa: F811
    two_episodes(lib_env)
    e = server.Engine(TOKEN)
    monkeypatch.setattr(e, "run_job", lambda jid: None)
    sid = "s_hajime-no-ippo"

    async def go(c):
        a = await (await c.get(f"/v1/series/{sid}/voices/Ippo/alternatives", headers=H)).json()
        assert a["character"] == "Ippo" and not a["locked"] and len(a["alternatives"]) >= 2
        clips = ",".join(a["alternatives"][0]["clips"])
        wav = await c.get(f"/v1/series/{sid}/voices/Ippo/sample", headers=H, params={"clips": clips})
        assert wav.status == 200 and wav.content_type == "audio/wav"
        nope = await c.get(f"/v1/series/{sid}/voices/Ippo/sample", headers=H, params={"clips": "c_nope"})
        assert nope.status == 404
        r = await c.patch(f"/v1/series/{sid}/voices", headers=H, json={"lock": {"character": "Ippo", "locked": True}})
        ip = {v["name"]: v for v in (await r.json())["characters"]}["Ippo"]
        assert ip["locked"] is True
        bad = await c.patch(f"/v1/series/{sid}/voices", headers=H, json={"lock": {"character": "Ippo", "locked": "yes"}})
        assert bad.status == 400

    api(e, go)


def test_a_speaker_correction_becomes_a_speaker_change(ep, monkeypatch):
    """v1 final: "line 2 is Kamogawa, not Takamura" → set_character for that line (no model needed)."""
    def never(*a, **kw):
        raise AssertionError("no model for a plain speaker correction")

    for text in ("line 2 is Kamogawa, not Takamura", "Line #2 should be kamogawa.", "#2 is Kamogawa instead of Takamura"):
        out = run(ep, monkeypatch, never, text)
        assert out["proposal"] == [{"id": 0, "type": "lines", "lines": [2], "change": {"character": "Kamogawa"},
                                    "label": "1 line (5:00-5:02) spoken by Kamogawa"}], text
        assert out["reply"] == "Line 2 will be spoken by Kamogawa." and out["estimate"]["lines"] == 1
    # said another way, the model is told it is set_character
    s = Script({"reply": "ok", "calls": [{"tool": "set_character", "args": {"lines": [3], "character": "Ippo"}}]})
    out = run(ep, monkeypatch, s, "the guy shouting at 5:10 is actually Ippo")
    assert out["proposal"][0]["change"] == {"character": "Ippo"} and "set_character" in s.kw[0]["system"]


def test_ask_uses_the_whole_chain_and_names_the_real_reasons(ep, monkeypatch):
    from kodama_engine.core import service  # noqa: PLC0415

    def down(*a, **kw):
        raise llm.AllFailed("ask kodama: no provider answered", ["Google Gemini's free daily limit is used up",
                                                                 "Groq isn't answering right now"])

    monkeypatch.setattr(ask, "ASK", down)
    with pytest.raises(service.Unavailable) as e:
        ask.ask(ep, "make Ippo louder")
    msg = str(e.value.args) + getattr(e.value, "message", "")
    assert "Google Gemini's free daily limit is used up; Groq isn't answering right now" in msg
    assert "busy" not in msg

"""M5b quick fixes: take fixes on PATCH /lines, voice matches, re-adapt, "describe the problem" (proposals only,
nothing saved), and line versions kept by a re-dub (listen + revert). No network: the LLM and the speaker
embeddings are replaced."""

from __future__ import annotations

import json

import numpy as np
import soundfile as sf
from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import glossary, server
from kodama_engine.core import quickfix, review
from kodama_engine.core import versions as lineversions
from kodama_engine.providers import gpu as gpus


def test_quick_fixes_describe_and_versions(api):  # noqa: F811
    data = api["data"]
    mp = api["monkeypatch"]
    for mod in (review, quickfix, lineversions):
        mp.setattr(mod, "DATA_ROOT", data)
    mp.setattr(glossary, "GLOSSARY_DIR", data / "glossary")
    prov = FakeRemote("colab", [["setup", "dubbing", "done"], ["setup", "dubbing", "done"]])
    mp.setitem(gpus.PROVIDERS, "colab", lambda: prov)
    asked = []

    def fake_ask(step, items, render, schema, **kw):
        asked.append((step, render(items)))
        if step == "quick fix adapt":
            if "fail" in render(items):
                raise RuntimeError("all providers busy")
            return schema(lines=[{"id": items[0]["id"], "dub_text": "Short one."}]), "fake-llm"
        return schema(fixes=[
            {"kind": "wrong_emotion", "line": A, "emotion": "excited", "why": "sounds bored"},
            {"kind": "wrong_voice", "line": B, "character": "Somebody", "why": "that is Somebody"},
            {"kind": "name", "name": "Nobody", "say": "No-bod-ee", "why": "not a name here"},
            {"kind": "cut_off", "line": 999, "why": "no such line"}]), "fake-llm"

    mp.setattr(quickfix, "ASK", fake_ask)
    mp.setattr(quickfix, "SIMILARITIES", lambda vocals, a, b, banks: {"Kamogawa": 0.31, "Ippo": 0.74, "Aoki": 0.12, "Yagi": 0.05})

    async def go():
        global A, B
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "colab", "evaluate": False}})
            jid = (await r.json())["jobs"][0]["id"]
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            ls = (await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json())["lines"]
            dubbed = [x for x in ls if not x["skip"]]
            A, B = dubbed[0]["id"], dubbed[1]["id"]
            assert all(x["versions"] == 0 and x["take"] is None for x in ls)
            res = data / "work" / "clips" / j["clip_id"] / "results"

            # voices: the top 3 audio matches, best first (from the report's voice banks)
            rep = json.loads((res / "report.json").read_text())
            (res / "voices").mkdir(exist_ok=True)
            rep["speakers"] = []
            for name in ("Kamogawa", "Ippo", "Aoki", "Yagi"):
                sf.write(res / "voices" / f"{name}.wav", np.zeros(16000, "float32"), 16000)
                rep["speakers"].append({"name": name, "type": "character", "bank": {"file": f"voices/{name}.wav"}})
            (res / "report.json").write_text(json.dumps(rep))
            v = await (await c.get(f"/v1/jobs/{jid}/lines/{A}/voices", headers=H)).json()
            assert [m["character"] for m in v["matches"]] == ["Ippo", "Kamogawa", "Aoki"]
            assert (await c.get(f"/v1/jobs/{jid}/lines/9999/voices", headers=H)).status == 404

            # re-adapt: a proposal only, nothing saved
            r = await c.post(f"/v1/jobs/{jid}/lines/{A}/adapt", headers=H, json={"mode": "shorter"})
            got = await r.json()
            assert r.status == 200 and got["dub_text"] == "Short one." and got["words"].endswith("words")
            assert "SHORTER" in asked[-1][1]
            assert (await c.post(f"/v1/jobs/{jid}/lines/{A}/adapt", headers=H, json={"mode": "x"})).status == 400
            r = await c.post(f"/v1/jobs/{jid}/lines/{A}/adapt", headers=H, json={"mode": "subtitle"})
            assert r.status == 200
            await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": B, "dub_text": "please fail"}]})
            r = await c.post(f"/v1/jobs/{jid}/lines/{B}/adapt", headers=H, json={"mode": "subtitle"})
            assert r.status == 503 and (await r.json())["error"]["code"] == "llm_unavailable"
            await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": B, "dub_text": dubbed[1]["dub_text"]}]})

            # describe: proposals for confirmation; what cannot be a fix is said in "note"; nothing is saved
            before = (data / "work" / "clips" / j["clip_id"] / "overrides.json").read_text()
            r = await c.post(f"/v1/jobs/{jid}/describe", headers=H, json={"text": "Ippo sounds bored at 0:01", "at_s": 1.0})
            d = await r.json()
            assert r.status == 200, d
            assert d["fixes"] == [
                {"line": A, "kind": "wrong_emotion", "change": {"new_take": True, "stronger_emotion": True, "emotion": "excited"},
                 "why": "sounds bored"},
                {"line": B, "kind": "wrong_voice", "change": {"character": "Somebody"}, "why": "that is Somebody"}]
            assert d["names"] == [] and "Nobody" in d["note"] and "no such line" in d["note"]
            assert "The player is at 0:01" in asked[-1][1] and f"#{A} [" in asked[-1][1]
            assert (data / "work" / "clips" / j["clip_id"] / "overrides.json").read_text() == before
            assert (await c.post(f"/v1/jobs/{jid}/describe", headers=H, json={"text": " "})).status == 400

            # take fixes on PATCH: saved as rules, shown as "take", pending until the re-dub
            r = await c.patch(f"/v1/jobs/{jid}/lines", headers=H,
                              json={"lines": [{"id": A, "new_take": True, "stronger_emotion": True, "emotion_from": B}]})
            row = next(x for x in (await r.json())["lines"] if x["id"] == A)
            assert row["pending"] and row["take"] == {"new_take": True, "stronger_emotion": True, "emotion_from": B,
                                                      "more_room": False}
            for bad in ({"id": A, "emotion_from": A}, {"id": A, "emotion_from": True}, {"id": A, "more_room": 1}):
                assert (await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [bad]})).status == 400

            # re-dub: the line as it was is kept (with its voice), then it can be heard and reverted
            (res / "lines").mkdir(exist_ok=True)
            sf.write(res / "lines" / f"{A}.wav", np.zeros(4800, "float32"), 48000)
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [A]})
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            lines_now = json.loads((data / "work" / "clips" / j["clip_id"] / "job" / "lines.json").read_text())["lines"]
            a_now = next(x for x in lines_now if x["id"] == A)
            assert a_now["emo_wide"] and a_now["emo_ref_line"] == B and isinstance(a_now["take_seed"], int)  # to the GPU
            row = next(x for x in (await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json())["lines"] if x["id"] == A)
            assert not row.get("pending") and row["take"]["new_take"] and row["versions"] == 1
            vs = await (await c.get(f"/v1/jobs/{jid}/lines/{A}/versions", headers=H)).json()
            assert vs["versions"][0]["version"] == 1 and vs["versions"][0]["audio"] and vs["versions"][0]["take"] is None
            assert vs["versions"][0]["dub_text"] == dubbed[0]["dub_text"]
            r = await c.get(f"/v1/jobs/{jid}/lines/{A}/versions/1/audio", headers=H)
            assert r.status == 200 and r.headers["Content-Type"] == "audio/wav"
            assert (await c.get(f"/v1/jobs/{jid}/lines/{A}/versions/7/audio", headers=H)).status == 404

            r = await c.post(f"/v1/jobs/{jid}/lines/{A}/versions/1/revert", headers=H)
            row = next(x for x in (await r.json())["lines"] if x["id"] == A)
            assert r.status == 200 and row["pending"] and row["take"] is None
            r = await c.post(f"/v1/jobs/{jid}/lines/{A}/versions/5/revert", headers=H)
            assert r.status == 404 and (await r.json())["error"]["code"] == "version_not_found"
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


A = B = 0


def test_worker_take_fixes_change_only_the_fixed_lines_keys():
    """The worker's cache keys: a line without take fixes keeps its key (no regeneration of every line);
    a new seed / wider emotion reference / more room gives the fixed line a new key."""
    import sys

    from kodama_engine.paths import COLAB_DIR

    sys.path.insert(0, str(COLAB_DIR))
    import colab_worker as w

    ln = {"id": 3, "dub_text": "Now, choose one.", "place": 1.0, "place_end": 2.0, "start": 0.9, "end": 2.2, "runon": 0.1}
    plain = w.line_key(ln, (100, 200), "sep")
    assert w.take_fix(ln) == {} and w.line_key(dict(ln), (100, 200), "sep") == plain
    for fix in ({"take_seed": 7}, {"emo_wide": True}, {"room_s": 1.5}, {"emo_ref_line": 4}):
        assert w.line_key({**ln, **fix}, (100, 200), "sep") != plain
    sr = w.SR
    a, b = w.ref_window(ln, 10 * sr)
    wa, wb = w.ref_window({**ln, "emo_wide": True}, 10 * sr)
    assert wa < a and wb > b  # a wider emotion reference
    oa, ob = w.ref_window({**ln, "emo_ref_window": [5.0, 7.0, 4.9, 7.2]}, 10 * sr)
    assert oa >= int(4.8 * sr) and ob <= int(7.3 * sr)  # another line's clip

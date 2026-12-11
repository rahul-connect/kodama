"""Applying fixes re-dubs only the fixed lines (docs/API.md "POST /v1/jobs/{id}/redub"): the re-dub's prepare keeps
every other line's script, speaker and run-on room, so a busy or changed language model can neither stop it nor
change other lines; the next batch of fixes can wait for a running re-dub and starts by itself."""

from __future__ import annotations

import json

from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import adapt, glossary, server
from kodama_engine.core import review, service
from kodama_engine.core.runner import prepare_args
from kodama_engine.core.store import Job
from kodama_engine.providers import gpu as gpus

KEYS = ("dub_text", "tts_text", "skip", "character", "borrow_s", "emotion_hint")


def test_kept_lines_never_reach_the_language_model(tmp_path, monkeypatch):
    lines = [{"id": i, "start": 2.0 * i, "end": 2.0 * i + 1.0, "duration": 1.0, "target": 1.0,
              "sub_text": f"Line number {i} here."} for i in range(1, 5)]
    keep = {i: {"sub_text": f"Line number {i} here.", "dub_text": f"Dub {i}", "skip": i == 3, "emotion_hint": "calm",
                "script_by": "gemini-3.8-flash", **({"borrow_s": 0.3} if i == 2 else {})} for i in range(1, 5)}
    calls = []

    def no_model(*a, **k):
        calls.append(a)
        raise AssertionError("the language model was asked")

    monkeypatch.setattr(adapt, "_call", no_model)
    out = {r["id"]: r for r in adapt.adapt_lines([dict(x) for x in lines], tmp_path, keep=keep)}
    assert out[1]["dub_text"] == "Dub 1" and out[4]["dub_text"] == "Dub 4" and out[3]["skip"]
    assert out[2]["borrow_s"] == 0.3 and "borrow_s" not in out[1]  # the run-on room exactly as last time
    assert out[4]["script_by"] == "gemini-3.8-flash" and not calls
    assert adapt.pending_batches([dict(x) for x in lines], tmp_path, keep=keep) == 0
    # a changed subtitle has no script yet: only that line goes to the model
    lines[1]["sub_text"] = "A new subtitle."
    sent = []
    real = adapt._batches
    monkeypatch.setattr(adapt, "_batches", lambda ls: (sent.append([x["id"] for x in ls]), real(ls))[1])
    assert adapt.pending_batches([dict(x) for x in lines], tmp_path, keep=keep) == 1
    assert sent == [[2]]


def test_a_fix_redub_keeps_the_script_and_improve_writes_again():
    from kodama_engine.core.states import State

    j = Job(id="j_x", file="/v.mkv", state=State.QUEUED, clip_id="c", options={"full": True}, progress={"fixes": True})
    assert "--keep-script" in prepare_args(j) and "--redo-weak" not in prepare_args(j)
    j.progress = {"improve": True}
    assert "--redo-weak" in prepare_args(j) and "--keep-script" not in prepare_args(j)
    j.progress = {}
    assert "--keep-script" not in prepare_args(j)


def test_applying_fixes_with_the_best_model_busy_changes_only_the_fixed_lines(api):  # noqa: F811
    data, mp = api["data"], api["monkeypatch"]
    mp.setattr(review, "DATA_ROOT", data)
    mp.setattr(glossary, "GLOSSARY_DIR", data / "glossary")
    prov = FakeRemote("colab", [["setup", "dubbing", "done"]] * 4)
    mp.setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "colab", "evaluate": False}})
            jid = (await r.json())["jobs"][0]["id"]
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            jl = data / "work" / "clips" / j["clip_id"] / "job" / "lines.json"
            before = {x["id"]: x for x in json.loads(jl.read_text())["lines"]}
            spoken = [i for i, x in before.items() if not x["skip"]]
            fixed, other = spoken[0], spoken[1:]
            # the script cache is gone (a new prompt or model would miss it) and the best model is busy
            for f in (data / "work" / "cache").glob("adapt_*.json"):
                f.unlink()
            mp.setenv("FAKE_LLM_SCRIPT_DOWN", "1")

            fixes = {str(fixed): {"new_take": True, "more_room": True, "suggested": "Re-dub with more time"}}
            await c.put(f"/v1/jobs/{jid}/review", headers=H, json={"fixes": fixes})
            await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": fixed, "new_take": True, "more_room": True}]})
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [fixed]})
            assert r.status == 202
            job = await r.json()
            assert job["redub_fixes"] == 1 and job["fixes_queued"] is False
            rw = await (await c.get(f"/v1/jobs/{jid}/review", headers=H)).json()
            assert rw["running"]["fixes"] == fixes and rw["running"]["line_ids"] == [fixed] and rw["fixes"] == {}

            # the next batch while it runs: saved, applied by the engine afterwards
            nxt = other[0]
            await c.put(f"/v1/jobs/{jid}/review", headers=H, json={"fixes": {str(nxt): {"skip": True, "suggested": "Keep the original voice"}}})
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [nxt], "when": "after"})
            assert r.status == 202 and (await r.json())["fixes_queued"] is True
            rw = await (await c.get(f"/v1/jobs/{jid}/review", headers=H)).json()
            assert rw["queued"]["line_ids"] == [nxt] and rw["running"]["line_ids"] == [fixed] and rw["fixes_waiting"] == 1

            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            for _ in range(200):  # the second batch starts by itself and finishes
                j = await (await c.get(f"/v1/jobs/{jid}", headers=H)).json()
                rw = await (await c.get(f"/v1/jobs/{jid}/review", headers=H)).json()
                if j["state"] == "done" and not rw["running"] and not rw["queued"] and len(prov.starts) == 3:
                    break
                await __import__("asyncio").sleep(0.1)
            assert len(prov.starts) == 3 and j["state"] == "done", j.get("error")
            assert rw["fixes"] == {} and rw["running"] is None and rw["queued"] is None and j["redub_fixes"] is None
            after = {x["id"]: x for x in json.loads(jl.read_text())["lines"]}
            for i in other[1:]:  # unfixed lines: exactly the same text, speaker and run-on room (cached audio)
                assert {k: after[i].get(k) for k in KEYS} == {k: before[i].get(k) for k in KEYS}, i
            assert after[nxt]["skip"] and after[fixed].get("room_s") and after[fixed].get("take_seed")
            assert not list((data / "work" / "cache").glob("adapt_*.json"))  # no dub script was asked for
            # "when": "after" with nothing running
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [fixed], "when": "after"})
            assert r.status == 409 and (await r.json())["error"]["code"] == "nothing_running"
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


def test_a_failed_redub_leaves_the_queued_fixes_for_apply(tmp_path):
    from kodama_engine.core.states import State
    from kodama_engine.core.store import Store

    st = Store()
    from test_m7e import working_job

    j = working_job(st, tmp_path, State.DONE)
    service.save_review_work(st, j.id, {"fixes": {"4": {"skip": True}}})
    service.applied_review_work(st, j.id, [4])
    service.save_review_work(st, j.id, {"fixes": {"5": {"skip": True}}})
    service.queue_review_work(st, j.id, [5])
    assert service.review_work(st, j.id)["queued"]["line_ids"] == [5]
    st.update(j.id, progress={"fixes": True})
    st.transition(j.id, State.QUEUED, "re-dub")
    st.transition(j.id, State.FAILED, "x")
    eng = server.Engine(TOKEN)
    assert eng.next_batch(st, j.id) is False
    r = service.review_work(st, j.id)
    # no finished video to go back to: it stays failed, and every fix waits again for Apply
    assert r["fixes"] == {"4": {"skip": True}, "5": {"skip": True}} and r["running"] is None and r["queued"] is None
    assert st.get(j.id).state == State.FAILED

"""M3: the local API (docs/API.md) with a fake remote GPU: create -> start -> WebSocket events ->
done, lines get/patch, redub, pause/cancel, errors (401/404/409/400), series stub, restart."""

from __future__ import annotations

import asyncio
import json
import time

import pytest
from aiohttp.test_utils import TestClient, TestServer
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import server
from kodama_engine.core import service
from kodama_engine.core.store import Store
from kodama_engine.providers import gpu as gpus

TOKEN = "test-token"
H = {"Authorization": f"Bearer {TOKEN}"}


@pytest.fixture
def api(setup, monkeypatch, tmp_path):  # noqa: F811
    store, _use = setup
    from kodama_engine.core import runner as runner_mod

    monkeypatch.setattr(service, "DATA_ROOT", runner_mod.DATA_ROOT)
    monkeypatch.setattr(server, "DATA_ROOT", runner_mod.DATA_ROOT)
    from kodama_engine.core import preflight

    monkeypatch.setattr(preflight, "DATA_ROOT", runner_mod.DATA_ROOT)
    video = next((runner_mod.DATA_ROOT / "input").glob("*.mkv"))
    return {"video": str(video), "data": runner_mod.DATA_ROOT, "monkeypatch": monkeypatch}


def run(coro):
    return asyncio.run(coro)


async def client(engine: server.Engine) -> TestClient:
    c = TestClient(TestServer(server.make_app(engine)))
    await c.start_server()
    return c


async def wait_state(c: TestClient, jid: str, states: set[str], timeout: float = 90) -> dict:
    end = time.time() + timeout
    while time.time() < end:
        j = await (await c.get(f"/v1/jobs/{jid}", headers=H)).json()
        if j["state"] in states and not j["running"]:
            return j
        await asyncio.sleep(0.2)
    raise AssertionError(f"{jid} never reached {states}: {j['state']}")


def test_full_job_over_the_api(api):
    prov = FakeRemote("colab", [["setup", "dubbing", "done"], ["setup", "dubbing", "done"]])
    api["monkeypatch"].setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            ws = await c.ws_connect("/v1/events")
            await ws.send_json({"token": TOKEN})
            assert (await ws.receive_json())["type"] == "hello"

            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]],
                                                          "options": {"gpu": "colab", "evaluate": False}})
            assert r.status == 201
            jid = (await r.json())["jobs"][0]["id"]
            r = await c.post(f"/v1/jobs/{jid}/start", headers=H)
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            log = (await (await c.get(f"/v1/jobs/{jid}/log", headers=H)).json())["text"]
            assert "Wrote output/" in log or "Wrote " in log
            for old in ("Next steps", "No Google Drive", "uv run assemble"):  # the manual notebook ending: CLI only
                assert old not in log
            assert j["output"] and j["progress"]["remote"]["closed"]

            seen = []
            while True:
                try:
                    seen.append(await ws.receive_json(timeout=1))
                except asyncio.TimeoutError:
                    break
            mine = [e for e in seen if e.get("job") == jid]
            states = [e["state"] for e in mine if e["type"] == "state"]
            assert states[:4] == ["queued", "preparing", "waiting_gpu", "dubbing"] and states[-1] == "done"
            assert any(e["type"] == "progress" and e.get("chunks") for e in mine)
            assert any(e["type"] == "finished" and e["output"] == j["output"] for e in mine)
            assert all({"type", "job", "ts"} <= set(e) for e in mine)

            # catch-up after a reconnect
            ev = await (await c.get(f"/v1/jobs/{jid}/events?limit=500", headers=H)).json()
            assert [h["to_state"] for h in ev["history"]][-1] == "done" and ev["events"]

            # preflight
            pf = await (await c.get(f"/v1/jobs/{jid}/preflight", headers=H)).json()
            assert pf["prepared"] and pf["dubbed_lines"] == 3 and "summary" in pf

            # lines: get, patch (saved as overrides, shown as pending), redub
            ls = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            assert ls["dubbed"] and len(ls["lines"]) >= 3
            first = next(l for l in ls["lines"] if not l["skip"])
            r = await c.patch(f"/v1/jobs/{jid}/lines", headers=H,
                              json={"lines": [{"id": first["id"], "dub_text": "Changed by the app.", "emotion": "calm"}]})
            assert r.status == 200
            row = next(l for l in (await r.json())["lines"] if l["id"] == first["id"])
            assert row["pending"] and row["dub_text"] == "Changed by the app." and row["emotion"] == "calm"
            ov = json.loads((api["data"] / "work" / "clips" / j["clip_id"] / "overrides.json").read_text())
            assert {"id": first["id"], "by": "app", "dub_text": "Changed by the app.", "emotion_hint": "calm"} in ov["lines"]
            r = await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": 9999, "skip": True}]})
            assert r.status == 400 and (await r.json())["error"]["code"] == "line_not_found"
            r = await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": first["id"], "start": 1}]})
            assert (await r.json())["error"]["code"] == "bad_field"

            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [first["id"]]})
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            assert len(prov.starts) == 2 and prov.starts[1]["cache"]  # the second run starts from the cache
            row = next(l for l in (await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json())["lines"]
                       if l["id"] == first["id"])
            assert row["dub_text"] == "Changed by the app." and not row.get("pending")

            # list, unknown series
            assert [x["id"] for x in (await (await c.get("/v1/jobs", headers=H)).json())["jobs"]] == [jid]
            assert "series" in await (await c.get("/v1/series", headers=H)).json()
            r = await c.delete("/v1/series/s_x", headers=H)
            assert r.status == 404 and (await r.json())["error"]["code"] == "series_not_found"
            await ws.close()
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


def test_errors_auth_and_control(api):
    prov = FakeRemote("colab", [["setup"] + ["dubbing"] * 10000])  # a run that never ends by itself
    prov.poll_s = 0.05
    api["monkeypatch"].setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.get("/v1/jobs")
            assert r.status == 401 and (await r.json())["error"]["code"] == "unauthorized"
            r = await c.get("/v1/jobs", headers={"Authorization": "Bearer nope"})
            assert r.status == 401
            ws = await c.ws_connect("/v1/events")
            await ws.send_json({"token": "nope"})
            assert (await ws.receive_json())["error"]["code"] == "unauthorized"
            assert (await ws.receive()).type.name in ("CLOSE", "CLOSED")

            r = await c.get("/v1/jobs/j_nope", headers=H)
            assert r.status == 404 and (await r.json())["error"]["code"] == "job_not_found"
            r = await c.get("/v1/nothing", headers=H)
            assert r.status == 404
            r = await c.post("/v1/jobs", headers=H, data="{not json")
            assert r.status == 400 and (await r.json())["error"]["code"] == "bad_json"
            r = await c.post("/v1/jobs", headers=H, json={"files": ["/no/such.mkv"]})
            assert r.status == 400 and (await r.json())["error"]["code"] == "video_missing"
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "nope"}})
            assert (await r.json())["error"]["code"] == "unknown_provider"

            jid = (await (await c.post("/v1/jobs", headers=H, json={"files": [api["video"]],
                                       "options": {"gpu": "colab"}})).json())["jobs"][0]["id"]
            r = await c.post(f"/v1/jobs/{jid}/resume", headers=H)
            assert r.status == 409 and (await r.json())["error"]["code"] == "invalid_transition"
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            end = time.time() + 60
            while (j := await (await c.get(f"/v1/jobs/{jid}", headers=H)).json())["state"] != "dubbing":
                assert time.time() < end, j
                await asyncio.sleep(0.1)
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H)
            assert r.status == 409 and (await r.json())["error"]["code"] == "job_busy"

            # pause: stops watching, the remote run goes on; resume re-attaches to the same run
            assert (await (await c.post(f"/v1/jobs/{jid}/pause", headers=H)).json())["state"] == "paused"
            j = await wait_state(c, jid, {"paused"})
            assert prov.released == 0
            assert (await (await c.post(f"/v1/jobs/{jid}/resume", headers=H)).json())["state"] == "dubbing"
            await asyncio.sleep(0.5)
            assert len(prov.starts) == 1
            # cancel: releases the GPU
            j = await (await c.post(f"/v1/jobs/{jid}/cancel", headers=H)).json()
            assert j["state"] == "failed" and j["error"]["code"] == "cancelled"
            end = time.time() + 30
            while prov.released == 0:
                assert time.time() < end
                await asyncio.sleep(0.1)
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


def test_restart_reattaches_remote_runs(api):
    """Jobs keep their state across an engine restart; a remote run is followed again."""
    prov = FakeRemote("colab", [["setup"] + ["dubbing"] * 10000])
    prov.poll_s = 0.05
    api["monkeypatch"].setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        jid = (await (await c.post("/v1/jobs", headers=H, json={"files": [api["video"]],
                                   "options": {"gpu": "colab", "evaluate": False}})).json())["jobs"][0]["id"]
        await c.post(f"/v1/jobs/{jid}/start", headers=H)
        end = time.time() + 60
        while (await (await c.get(f"/v1/jobs/{jid}", headers=H)).json())["state"] != "dubbing":
            assert time.time() < end
            await asyncio.sleep(0.1)
        await c.close()
        eng.shutdown(10)  # engine stops: the remote run goes on
        assert Store().get(jid).state.value == "dubbing" and prov.released == 0

        prov.plans.append([])  # (not used: the same run is re-attached)
        h = Store().get(jid).progress["remote"]
        h["steps"] = ["dubbing", "done"]
        st = Store()
        st.update(jid, progress={**st.get(jid).progress, "remote": h})
        eng2 = server.Engine(TOKEN)
        assert eng2.reattach_remote() == [jid]
        c2 = await client(eng2)
        try:
            j = await wait_state(c2, jid, {"done", "failed"})
            assert j["state"] == "done" and len(prov.starts) == 1
        finally:
            await c2.close()
            eng2.shutdown(5)

    run(go())


def test_keys_in_memory_only(api, tmp_path):
    import os

    from kodama_engine.core import keys as appkeys

    mp = api["monkeypatch"]
    for env in appkeys.NAMES.values():
        mp.delenv(env, raising=False)
    mp.setattr(appkeys, "_from_app", set())
    mp.setattr(appkeys, "_before", {})
    secret = "AIza-test-secret-123"

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.put("/v1/keys", json={"gemini": secret})
            assert r.status == 401
            r = await c.put("/v1/keys", headers=H, json={"gemini": secret, "groq": "gsk_x"})
            assert r.status == 200
            out = await r.text()
            assert secret not in out and json.loads(out)["keys"]["gemini"] == "app"
            assert os.environ["GEMINI_API_KEY"] == secret
            r = await c.put("/v1/keys", headers=H, json={"gemini": None})
            assert (await r.json())["keys"]["gemini"] in (None, "env")
            assert (await (await c.get("/v1/keys", headers=H)).json())["keys"]["groq"] == "app"
            r = await c.put("/v1/keys", headers=H, json={"nope": "x"})
            assert r.status == 400 and (await r.json())["error"]["code"] == "bad_key"
            r = await c.put("/v1/keys", headers=H, json={"groq": "a\nb"})
            assert r.status == 400
        finally:
            await c.close()
            eng.shutdown(1)

    run(go())
    from kodama_engine.core.appdata import app_dir

    for p in app_dir().rglob("*"):  # nothing in the app-data folder holds the key
        if p.is_file():
            assert secret.encode() not in p.read_bytes(), p

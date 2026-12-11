"""`POST /v1/estimate`: the pre-flight estimate of videos in the add-videos list, before any job exists (fakes only)."""
from __future__ import annotations

import asyncio

from kodama_engine import server, source
from kodama_engine.core import preflight


def fake_probe(monkeypatch, lengths: dict[str, float]):
    monkeypatch.setattr(source, "probe", lambda p: {"duration_s": lengths[p.name], "audio": [], "subtitles": []})


def test_each_video_and_the_batch(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    monkeypatch.setattr(preflight, "DATA_ROOT", tmp_path)
    fake_probe(monkeypatch, {"Ep 1.mkv": 1440.0, "Ep 2.mkv": 1440.0})
    whole = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}], "colab")
    clip = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv"), "start": "1:45", "duration": 120}], "colab")
    w, c = whole["videos"][0], clip["videos"][0]
    assert w["video_s"] == 1440.0 and c["video_s"] == 120.0
    assert w["gpu_minutes"] > c["gpu_minutes"] > 0 and w["colab_units"] > 0  # the clip changes the estimate
    two = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}, {"file": str(tmp_path / "Ep 2.mkv")}], "colab")
    t = two["total"]
    # one Colab session for the batch: its setup counted once
    assert t["setup_shared_minutes"] > 0
    assert abs(t["gpu_minutes"] - (2 * w["gpu_minutes"] - t["setup_shared_minutes"])) < 0.2
    assert t["colab_units"] > w["colab_units"]
    k1 = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}], "kaggle")
    k2 = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}, {"file": str(tmp_path / "Ep 2.mkv")}], "kaggle")
    assert k2["total"]["setup_shared_minutes"] == 0  # Kaggle sets up every run
    assert abs(k2["total"]["gpu_minutes"] - 2 * k1["videos"][0]["gpu_minutes"]) < 0.2
    assert t["text"].startswith("About ") and "Colab units" in t["text"]
    assert ("fits today's limit" in t["text"]) == (t["limited_by"] != "gpu")


def test_subtitles_only_needs_no_gpu_and_a_bad_file_does_not_count(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    monkeypatch.setattr(preflight, "DATA_ROOT", tmp_path)
    fake_probe(monkeypatch, {"Ep 1.mkv": 600.0})
    out = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv"), "subtitles_only": True},
                           {"file": str(tmp_path / "missing.mkv")}], "kaggle")
    assert out["videos"][0]["gpu_minutes"] == 0 and out["videos"][0]["colab_units"] is None
    assert out["videos"][1]["error"]["code"] == "estimate_failed"
    assert out["total"]["gpu_minutes"] == 0 and out["total"]["text"].startswith("No GPU needed")


def test_language_model_limits_add_a_note(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    monkeypatch.setattr(preflight, "DATA_ROOT", tmp_path)
    fake_probe(monkeypatch, {"Ep 1.mkv": 1440.0})
    real = preflight.estimate

    def short(*a, **k):
        e = real(*a, **k)
        e.llm_requests, e.llm_requests_left = 30, 12
        return e

    monkeypatch.setattr(preflight, "estimate", short)
    t = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}], "colab")["total"]
    assert not t["fits"] and t["limited_by"] == "llm"
    assert t["llm_note"].startswith("Language models: about 30 requests are needed and 12 are left today")


def test_the_route(tmp_path, monkeypatch):
    from aiohttp.test_utils import TestClient, TestServer

    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    monkeypatch.setattr(preflight, "DATA_ROOT", tmp_path)
    fake_probe(monkeypatch, {"Ep 1.mkv": 300.0})
    H = {"Authorization": "Bearer t"}

    async def go():
        c = TestClient(TestServer(server.make_app(server.Engine("t"))))
        await c.start_server()
        try:
            r = await c.post("/v1/estimate", headers=H, json={"videos": [{"file": str(tmp_path / "Ep 1.mkv")}]})
            assert r.status == 200 and (await r.json())["videos"][0]["video_s"] == 300.0
            r = await c.post("/v1/estimate", headers=H, json={"videos": "x"})
            assert r.status == 400
        finally:
            await c.close()

    asyncio.run(go())


def test_a_large_batch_says_its_share_of_the_month(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    monkeypatch.setattr(preflight, "DATA_ROOT", tmp_path)
    fake_probe(monkeypatch, {f"Ep {i}.mkv": 1440.0 for i in range(1, 40)} | {"Short.mkv": 120.0})
    small = preflight.batch([{"file": str(tmp_path / "Short.mkv")}], "colab")["total"]
    assert small["large"] is False and small["units_limit"] == 100.0 and 0 < small["units_share"] < 0.1
    big = preflight.batch([{"file": str(tmp_path / f"Ep {i}.mkv")} for i in range(1, 40)], "colab")["total"]
    assert big["large"] is True and big["colab_units"] > 10
    assert abs(big["units_share"] - big["colab_units"] / 100) < 0.01
    kaggle = preflight.batch([{"file": str(tmp_path / "Ep 1.mkv")}], "kaggle")["total"]
    assert kaggle["units_limit"] is None and kaggle["large"] is False  # Kaggle counts hours


def test_drafts_are_kept_in_the_job_database(tmp_path, monkeypatch):
    from aiohttp.test_utils import TestClient, TestServer

    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "app"))
    there = tmp_path / "Ep 1.mkv"
    there.write_bytes(b"x")
    H = {"Authorization": "Bearer t"}
    rows = [{"file": str(there), "choices": {"ticked": True, "clip": {"start": "1:45", "end": "3:45"}, "series": "X"}},
            {"file": str(tmp_path / "gone.mkv"), "choices": {"subtitles_only": True}}]

    async def go():
        c = TestClient(TestServer(server.make_app(server.Engine("t"))))
        await c.start_server()
        try:
            r = await c.get("/v1/drafts", headers=H)
            assert (await r.json()) == {"drafts": []}
            r = await c.put("/v1/drafts", headers=H, json={"drafts": rows})
            got = (await r.json())["drafts"]
            assert [d["file"] for d in got] == [str(there), str(tmp_path / "gone.mkv")]
            assert got[0]["choices"]["clip"] == {"start": "1:45", "end": "3:45"} and got[0]["exists"] is True
            assert got[1]["exists"] is False
            r = await c.put("/v1/drafts", headers=H, json={"drafts": "x"})
            assert r.status == 400
        finally:
            await c.close()
        # a new engine (restart) reads the same list from jobs.db
        c = TestClient(TestServer(server.make_app(server.Engine("t"))))
        await c.start_server()
        try:
            r = await c.get("/v1/drafts", headers=H)
            assert [d["file"] for d in (await r.json())["drafts"]] == [str(there), str(tmp_path / "gone.mkv")]
            await c.put("/v1/drafts", headers=H, json={"drafts": rows[1:]})
            assert len((await (await c.get("/v1/drafts", headers=H)).json())["drafts"]) == 1
        finally:
            await c.close()

    asyncio.run(go())


def test_a_cached_probe_gets_todays_wording(tmp_path, monkeypatch):
    """An unsure language reads "Japanese audio (probably)", also for videos probed before the wording changed."""
    import json

    monkeypatch.setenv("KODAMA_DATA_ROOT", str(tmp_path))
    v = tmp_path / "Ep 1.mkv"
    v.write_bytes(b"x")
    audio = [{"index": 1, "language": "ja", "tag": None, "detected": "ja", "votes": {}, "sure": False, "note": None,
              "number": 1, "title": None, "default": True}]
    old = {"file": str(v), "duration_s": 60.0, "audio": audio, "subtitles": [],
           "plan": {"summary": "Japanese audio (?) · no subtitles"}}
    cp = source.cache_dir() / f"{source._key(v.resolve())}.json"
    cp.parent.mkdir(parents=True)
    cp.write_text(json.dumps(old))
    p = source.probe(v)
    assert "(probably)" in p["plan"]["summary"] and "(?)" not in p["plan"]["summary"]

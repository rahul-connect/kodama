"""`POST /v1/estimate`: the pre-flight estimate of videos in the add-videos list, before any job exists (fakes only)."""
from __future__ import annotations

import asyncio

from dubpoc import server, source
from dubpoc.core import preflight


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
    assert abs(t["gpu_minutes"] - 2 * w["gpu_minutes"]) < 0.2 and t["colab_units"] > w["colab_units"]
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

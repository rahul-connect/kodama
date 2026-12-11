"""M7d part 2: GPU provider "This computer" (hardware check, download with progress, a run driven like a remote
one), the pre-flight with language-model limits (requests + tokens per day and minute) next to the GPU quota,
and jobs that wait for a quota reset and continue by themselves."""

from __future__ import annotations

import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import pytest

from kodama_engine import server
from kodama_engine.core import local_gpu, preflight, quota
from kodama_engine.core.events import ErrorInfo
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.core.usage import Meter
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers import local
from test_api import H, TOKEN, client, run  # noqa: F401
from test_remote import setup  # noqa: F401  (fixture)

HERE = Path(__file__).resolve().parent
M1_8GB = {"system": "Darwin", "machine": "arm64", "memory_gb": 8, "nvidia": []}
M2_16GB = {"system": "Darwin", "machine": "arm64", "memory_gb": 16, "nvidia": []}
PC_12GB = {"system": "Windows", "machine": "amd64", "memory_gb": 32, "nvidia": [("NVIDIA GeForce RTX 4070", 12.0)]}


@pytest.fixture(autouse=True)
def clean(home, monkeypatch):  # the app-data folder is conftest's `home` (a temporary one)
    for k in ("GEMINI_API_KEY", "GROQ_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY"):
        monkeypatch.delenv(k, raising=False)


def fake_hw(monkeypatch, hw):
    monkeypatch.setattr(local_gpu, "PROBE", lambda: hw)
    monkeypatch.setattr(local_gpu, "free_gb", lambda: 500.0)
    monkeypatch.setattr(local_gpu, "python", lambda: Path(sys.executable))


# ------------------------------------------------------------------ hardware check
def test_hardware_check_in_plain_words():
    a = local_gpu.assess(M1_8GB)
    assert not a["ok"] and a["reason"].startswith("This Mac has 8 GB of memory") and "16 GB" in a["reason"]
    assert "\n" not in a["reason"]
    a = local_gpu.assess(M2_16GB)
    assert a["ok"] and a["kind"] == "mps" and a["experimental"] and "slow" in a["speed"]
    a = local_gpu.assess({**M2_16GB, "machine": "x86_64"})
    assert not a["ok"] and "Intel" in a["reason"]
    a = local_gpu.assess(PC_12GB)
    assert a["ok"] and a["kind"] == "cuda" and not a["experimental"] and a["memory_gb"] == 12.0
    a = local_gpu.assess({**PC_12GB, "nvidia": [("NVIDIA GeForce GTX 1660", 6.0)]})
    assert not a["ok"] and "6 GB of graphics memory" in a["reason"] and "8 GB" in a["reason"]
    a = local_gpu.assess({**PC_12GB, "nvidia": []})
    assert not a["ok"] and "No NVIDIA graphics card" in a["reason"]


def test_not_offered_on_an_8gb_mac(monkeypatch):
    fake_hw(monkeypatch, M1_8GB)
    st = local.LocalGPU().status()
    assert st["status"] == "unavailable" and st["offered"] is False and "8 GB" in st["message"]
    with pytest.raises(ValueError, match="8 GB"):
        local_gpu.install()
    with pytest.raises(gpus.GPUProviderError) as e:
        local.LocalGPU().check()
    assert e.value.err.code == "gpu_unavailable"  # a fallback reason: the next provider takes the job
    assert isinstance(gpus.get("local_nvidia"), local.LocalGPU)  # the old id still works


def test_download_with_progress_then_ready(monkeypatch):
    fake_hw(monkeypatch, PC_12GB)
    monkeypatch.setattr(local_gpu, "_uv", lambda: "uv")
    ran = []
    monkeypatch.setattr(local_gpu, "RUN", lambda what, log: ran.append(what if callable(what) else what[:3]))
    s = local_gpu.status()
    assert s["state"] == "not_installed" and s["download_gb"] > 10 and s["items"][0]["label"].endswith("NVIDIA")
    assert local.LocalGPU().status()["message"].startswith("The voice tools are not downloaded yet")
    local_gpu.install()
    local_gpu._thread.join(10)
    s = local_gpu.status()
    assert s["state"] == "ready" and s["steps_done"] == s["steps"] == len(ran) == 5
    assert local.LocalGPU().status()["status"] == "ready"
    assert local_gpu.remove() and local_gpu.status()["state"] == "not_installed"


def test_a_failed_download_says_so_and_can_be_retried(monkeypatch):
    fake_hw(monkeypatch, M2_16GB)
    monkeypatch.setattr(local_gpu, "_uv", lambda: "uv")

    def boom(what, log):
        if not callable(what) and "torch" in what:
            raise RuntimeError("uv stopped with an error (exit 2).")

    monkeypatch.setattr(local_gpu, "RUN", boom)
    local_gpu.install()
    local_gpu._thread.join(10)
    s = local_gpu.status()
    assert s["state"] == "failed" and "exit 2" in s["error"] and "Download" in s["error"] and s["step"] == "PyTorch"


def test_local_gpu_api(monkeypatch):
    fake_hw(monkeypatch, M1_8GB)

    async def go():
        c = await client(server.Engine(token=TOKEN))
        try:
            d = await (await c.get("/v1/gpu/local", headers=H)).json()
            assert not d["ok"] and "8 GB" in d["reason"] and d["state"] == "not_installed"
            r = await c.post("/v1/gpu/local/install", headers=H)
            assert r.status == 409 and (await r.json())["error"]["code"] == "local_gpu_unavailable"
            sysinfo = await (await c.get("/v1/system", headers=H)).json()
            assert sysinfo["local_gpu"]["ok"] is False
            row = next(p for p in sysinfo["providers"]["gpu"] if p["id"] == "local")
            assert row["offered"] is False and "quota" not in row
            r = await c.delete("/v1/gpu/local", headers=H)
            assert (await r.json())["removed"] is False
        finally:
            await c.close()

    run(go())


def test_a_job_runs_on_this_computer(setup, monkeypatch):  # noqa: F811
    store, use = setup
    fake_hw(monkeypatch, PC_12GB)
    local_gpu._save(state="ready", kind="cuda")
    monkeypatch.setattr(local.LocalGPU, "WORKER", [sys.executable, str(HERE / "fake_worker.py")])
    monkeypatch.setattr(local.LocalGPU, "poll_s", 0.2)
    j, r = use(local.LocalGPU())
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE, j.error
    assert j.progress["remote"]["closed"] and j.progress["remote"]["remote_state"] == "done"
    assert Path(j.output).exists()


# ------------------------------------------------------------------ resets and limits
def test_reset_times():
    now = datetime(2026, 12, 2, 15, 0, tzinfo=timezone.utc).timestamp()  # a Wednesday
    assert datetime.fromtimestamp(quota.next_reset("day", now), timezone.utc) == datetime(2026, 12, 3, tzinfo=timezone.utc)
    assert datetime.fromtimestamp(quota.next_reset("week", now), timezone.utc) == datetime(2026, 12, 7, tzinfo=timezone.utc)
    assert datetime.fromtimestamp(quota.next_reset("month", now), timezone.utc) == datetime(2027, 1, 1, tzinfo=timezone.utc)
    g = datetime.fromtimestamp(quota.next_reset("day", now, "gemini"), timezone.utc)
    assert g.hour == 8 and g.day == 3  # midnight in California (PST = UTC-8)
    assert quota.when(now + 3600, now).count(":") == 1


def test_preflight_counts_tokens_and_minute_limits(home, monkeypatch):
    (home).mkdir(parents=True, exist_ok=True)
    (home / "limits.json").write_text(json.dumps({"llm_limits": {"groq": {"tpd": 50_000, "rpd": 1000}}}))
    s = Store(home / "jobs.db")
    j = s.create("/v/new.mkv", {"full": True, "duration": 1380}, clip_id="new", gpu_provider="manual")
    e = preflight.estimate(j, llm_chain=["groq/openai/gpt-oss-120b"])
    lim = e.llm_limits[0]
    assert lim["provider"] == "groq" and lim["tokens_per_day"] == 50_000 and lim["tokens_per_minute"] == 8000
    # 23 min: ~345 lines -> 4 script batches of ~20k tokens: far more than 50k tokens a day
    assert e.llm_tokens > 50_000 and e.llm_requests_left < e.llm_requests and e.can_dub_minutes == 0
    assert e.limited_by == "llm" and e.resume_at and "Groq's daily limit" in e.summary
    assert any("per-minute limit adds about" in n for n in e.notes)
    s.close()


def test_preflight_with_room_left_says_all_fits(home):
    s = Store(home / "jobs.db")
    j = s.create("/v/new.mkv", {"full": True, "duration": 600}, clip_id="new2", gpu_provider="manual")
    e = preflight.estimate(j, llm_chain=["gemini-x"])
    assert e.limited_by is None and e.resume_at is None and e.summary.startswith("Can dub all 10 min now")
    s.close()


# ------------------------------------------------------------------ waiting for a reset, then on by itself
def test_llm_quota_waits_and_continues_by_itself(setup, monkeypatch):  # noqa: F811
    store, use = setup
    monkeypatch.setenv("GEMINI_API_KEY", "k")
    # only Gemini (a Groq key in the repo's .env would reset at UTC midnight: before Gemini's after 08:00 UTC)
    monkeypatch.setattr(quota, "configured_kinds", lambda: ["gemini"])
    from test_remote import FakeRemote

    j, r = use(FakeRemote("colab", [["done"]]))
    store.transition(j.id, State.PREPARING)
    j = r.fail(j.id, ErrorInfo("llm_quota", "The free LLM quotas are used up for now.", "Later."))
    assert j.state == State.PAUSED and j.resume_state == State.PREPARING and not j.error
    assert j.progress["resume_at"] == round(quota.next_reset("day", kind="gemini"))
    assert "continues automatically after" in j.progress["notice"]["message"]
    assert any(e["type"] == "warning" and e["code"] == "quota_wait" for e in store.events(j.id, 50))

    eng = server.Engine(token=TOKEN)
    started = []
    monkeypatch.setattr(eng, "run_job", started.append)
    assert eng.auto_resume(now=time.time()) == []  # not yet
    assert eng.auto_resume(now=j.progress["resume_at"] + 1) == [j.id] and started == [j.id]
    j = store.get(j.id)
    assert j.state == State.PREPARING and "resume_at" not in j.progress and "notice" not in j.progress
    ev = [e for e in eng.store.events(j.id, 50) if e["type"] == "resumed"]
    assert ev and ev[0]["reason"] == "llm" and "continues now" in ev[0]["message"]


def test_gpu_quota_with_no_fallback_waits_for_the_reset(setup, monkeypatch):  # noqa: F811
    store, use = setup
    from test_remote import FakeRemote

    class NoQuota(FakeRemote):
        def check(self):
            raise gpus.GPUProviderError(ErrorInfo("gpu_quota_exhausted", "No Kaggle hours left.", "Wait."))

    j, r = use(NoQuota("kaggle", [["done"]]))
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.PAUSED and j.progress["resume_reason"] == "gpu"
    assert j.progress["resume_at"] == round(quota.next_reset("week"))  # Kaggle: Monday 00:00 UTC
    assert "Kaggle GPU quota" in j.progress["notice"]["message"]

    async def go():  # the job tells the app when it goes on; a manual Start clears the wait
        eng = server.Engine(token=TOKEN)
        eng.run_job = lambda jid: None
        c = await client(eng)
        try:
            d = await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json()
            assert d["resume_at"] == j.progress["resume_at"] and d["resume_reason"] == "gpu"
            await c.post(f"/v1/jobs/{j.id}/resume", headers=H)
            d = await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json()
            assert d["resume_at"] is None and d["state"] == "queued"
        finally:
            await c.close()

    run(go())


def test_partial_dub_stays_watchable_and_continues_after_the_reset(setup, monkeypatch):  # noqa: F811
    store, use = setup
    from test_remote import FakeRemote

    j, r = use(FakeRemote("colab", [["done"]]))
    for st in (State.PREPARING, State.WAITING_GPU, State.DUBBING, State.ASSEMBLING):
        store.transition(j.id, st)
    store.transition(j.id, State.PARTIAL, output="/out/ep (partial).mkv")
    Meter().record_gpu("colab", 100, "Tesla T4", units=False)
    Meter().record_units("colab", 100)  # the month's units are gone
    j = r.wait_for_reset(j.id, None, partial=True)
    assert j.state == State.PARTIAL and j.output and j.progress["resume_at"] == round(quota.next_reset("month"))
    eng = server.Engine(token=TOKEN)
    eng.run_job = lambda jid: None
    assert eng.auto_resume(now=j.progress["resume_at"] + 1) == [j.id]
    assert store.get(j.id).state == State.WAITING_GPU

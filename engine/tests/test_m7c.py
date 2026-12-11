"""M7c: Speed up GPU setup (opt-in stored environment). The GPU-side archive (engine/colab/env_cache.py: key,
pack + store, restore, fallback on another key or a broken file, free space), the settings API (off by default,
Kaggle on / off / delete, Colab "not available yet"), how a Kaggle run attaches the stored copy, and the estimate."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from aiohttp.test_utils import TestClient, TestServer

from kodama_engine import server
from kodama_engine.core import gpu_cache
from kodama_engine.paths import COLAB_DIR
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers import remote

TOKEN = "t" * 32
H = {"Authorization": f"Bearer {TOKEN}"}
EC = COLAB_DIR / "env_cache.py"
needs_zstd = pytest.mark.skipif(not shutil.which("zstd"), reason="zstd not installed")


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "home"))
    yield
    for p in gpu_cache.PROVIDERS:
        gpu_cache.wait_idle(p)


# ------------------------------------------------------------------ GPU side: env_cache.py
def ec(tmp: Path, *args: str, **env) -> subprocess.CompletedProcess:
    e = {**os.environ, "ENV_CACHE_STATE": str(tmp / "state.json"), "ENV_CACHE_SNAP": str(tmp / "snap.json"),
         "ENV_CACHE_LOCAL": str(tmp / "local"), **env}
    return subprocess.run([sys.executable, str(EC), *args], env=e, capture_output=True, text=True)


def state(tmp: Path) -> dict:
    return json.loads((tmp / "state.json").read_text())


def test_key_changes_with_every_part(tmp_path):
    base = ["3.11", "2.8.0+cu128", "12.8", "abc123", "r1"]
    k = ec(tmp_path, "key", *base).stdout.strip()
    assert len(k) == 16 and ec(tmp_path, "key", *base).stdout.strip() == k
    for i in range(5):
        other = list(base)
        other[i] += "x"
        assert ec(tmp_path, "key", *other).stdout.strip() != k


def make_env(root: Path) -> Path:
    tts = root / "index-tts"
    (tts / ".venv" / "lib").mkdir(parents=True)
    (tts / ".venv" / "lib" / "mod.py").write_text("x = 1\n" * 1000)
    (tts / ".venv" / ".kodama_ok").write_text("")
    (tts / "pkg" / "tests").mkdir(parents=True)
    (tts / "pkg" / "tests" / "t.py").write_text("test")
    (tts / "pkg" / "testing").mkdir()
    (tts / "pkg" / "testing" / "keep.py").write_text("keep")
    (tts / "pkg" / "__pycache__").mkdir()
    (tts / "pkg" / "__pycache__" / "a.cpython-311.pyc").write_bytes(b"pyc")
    (tts / "docs").mkdir()
    (tts / "docs" / "readme.md").write_text("docs")
    (tts / "checkpoints_2").symlink_to(root)
    return tts


@needs_zstd
def test_store_then_restore_round_trip(tmp_path):
    tts = make_env(tmp_path / "vm")
    store = tmp_path / "drive" / "Kodama" / "gpu-cache"
    k = ec(tmp_path, "key", "3.11", "2.8", "12.8", "abc", "r").stdout.strip()
    ec(tmp_path, "sys-before")
    r = ec(tmp_path, "save", k, str(tts), ENV_CACHE_OUT=str(store), ENV_CACHE_MIN_FREE_GB="0")
    assert r.returncode == 0, r.stdout + r.stderr
    st = state(tmp_path)
    assert st["state"] == "saved" and st["bytes"] > 0
    arc = store / f"colab-env-{k}.tar.zst"
    assert arc.exists() and (store / f"colab-env-{k}.json").exists()
    assert "archive" in r.stdout and "free" in r.stdout  # the size is printed before it is stored

    listing = subprocess.run(f"zstd -d -c '{arc}' | tar -t", shell=True, capture_output=True, text=True).stdout
    assert "mod.py" in listing and "testing/keep.py" in listing
    assert "tests/t.py" not in listing and ".pyc" not in listing and "docs/readme.md" not in listing
    assert "checkpoints_2" not in listing  # the weights link: never in the archive

    shutil.rmtree(tts)  # a fresh VM
    r = ec(tmp_path, "restore", k, ENV_CACHE_IN=str(store))
    assert r.returncode == 0, r.stdout + r.stderr
    assert (tts / ".venv" / "lib" / "mod.py").read_text().startswith("x = 1")
    assert state(tmp_path)["state"] == "restored"


@needs_zstd
def test_other_key_or_broken_archive_means_normal_install(tmp_path):
    tts = make_env(tmp_path / "vm")
    store = tmp_path / "store"
    ec(tmp_path, "sys-before")
    assert ec(tmp_path, "save", "oldkey0000000000", str(tts), ENV_CACHE_OUT=str(store), ENV_CACHE_MIN_FREE_GB="0").returncode == 0
    r = ec(tmp_path, "restore", "newkey0000000000", ENV_CACHE_IN=str(store))
    assert r.returncode == 1 and "another setup" in r.stdout
    assert state(tmp_path)["state"] == "mismatch" and state(tmp_path)["old_key"] == "oldkey0000000000"
    # the next store replaces the old key
    assert ec(tmp_path, "save", "newkey0000000000", str(tts), ENV_CACHE_OUT=str(store), ENV_CACHE_MIN_FREE_GB="0").returncode == 0
    assert [p.name for p in store.glob("*.tar.zst")] == ["colab-env-newkey0000000000.tar.zst"]
    # a damaged file: unpacking fails, the run installs normally
    (store / "colab-env-newkey0000000000.tar.zst").write_bytes(b"not zstd")
    r = ec(tmp_path, "restore", "newkey0000000000", ENV_CACHE_IN=str(store))
    assert r.returncode == 1 and state(tmp_path)["state"] == "broken"
    assert ec(tmp_path, "restore", "x", ENV_CACHE_IN=str(tmp_path / "empty")).returncode == 1
    assert state(tmp_path)["state"] == "missing"


@needs_zstd
def test_not_stored_without_free_space_or_when_too_big(tmp_path):
    tts = make_env(tmp_path / "vm")
    store = tmp_path / "store"
    ec(tmp_path, "sys-before")
    r = ec(tmp_path, "save", "k" * 16, str(tts), ENV_CACHE_OUT=str(store), ENV_CACHE_MIN_FREE_GB="1000000")
    assert r.returncode == 0 and state(tmp_path)["state"] == "skipped" and "space" in state(tmp_path)["reason"]
    assert not list(store.glob("*.tar.zst"))
    r = ec(tmp_path, "save", "k" * 16, str(tts), ENV_CACHE_OUT=str(store), ENV_CACHE_MIN_FREE_GB="0", ENV_CACHE_MAX_GB="0")
    assert state(tmp_path)["state"] == "skipped" and "over" in state(tmp_path)["reason"]


def test_setup_script_uses_the_cache_only_when_asked():
    s = (COLAB_DIR / "setup_runtime.sh").read_text()
    assert 'EC=0; [ -n "${ENV_CACHE_IN:-}${ENV_CACHE_OUT:-}" ]' in s  # off unless the engine sets it
    assert "env_cache.py restore" in s and "env_cache.py save" in s
    assert subprocess.run(["bash", "-n", str(COLAB_DIR / "setup_runtime.sh")]).returncode == 0
    # shipped with every job and with a warm-up
    assert "env_cache.py" in (Path(remote.__file__).parents[1] / "prepare.py").read_text()
    assert "env_cache.py" in remote.ColabGPU.SETUP_FILES  # warm-ups: ready for a Colab store later


# ------------------------------------------------------------------ settings API
class FakeKaggleDel(remote.KaggleGPU):
    def __init__(self):
        self.deleted = []

    def delete_cache(self, source):
        self.deleted.append(source)


async def client(eng) -> TestClient:
    c = TestClient(TestServer(server.make_app(eng)))
    await c.start_server()
    return c


async def settle(c, prov):
    for _ in range(200):
        d = await (await c.get("/v1/gpu/settings", headers=H)).json()
        if d["env_cache"][prov]["status"] != "deleting":
            return d["env_cache"][prov]
        await asyncio.sleep(0.02)
    raise AssertionError("still deleting")


def test_settings_api_flow(monkeypatch):
    kag = FakeKaggleDel()
    monkeypatch.setitem(gpus.PROVIDERS, "kaggle", lambda: kag)

    async def go():
        c = await client(server.Engine(TOKEN))
        try:
            d = await (await c.get("/v1/gpu/settings", headers=H)).json()
            assert d["env_cache"]["kaggle"] == {"available": True, "on": False, "status": "off", "bytes": None,
                                                "saved_at": None, "message": None}
            col = d["env_cache"]["colab"]
            assert col["available"] is False and col["status"] == "unavailable" and "Not available yet" in col["message"]
            assert "keep_after_min" in d  # the M6c settings stay

            r = await c.put("/v1/gpu/settings", headers=H, json={"env_cache": {"kaggle": True}})
            assert (await r.json())["env_cache"]["kaggle"]["status"] == "on"
            assert gpu_cache.enabled("kaggle")

            r = await c.put("/v1/gpu/settings", headers=H, json={"env_cache": {"colab": True}})
            assert r.status == 400 and (await r.json())["error"]["code"] == "not_available"
            assert (await c.post("/v1/gpu/cache/colab/delete", headers=H)).status == 400

            # off keeps the copy; delete removes the notebook that holds it
            gpu_cache.update("kaggle", source="me/kodama-j-1", bytes=2_900_000_000, saved_at="2026-12-04T10:00:00Z")
            r = await c.put("/v1/gpu/settings", headers=H, json={"env_cache": {"kaggle": False}})
            st = (await r.json())["env_cache"]["kaggle"]
            assert st["status"] == "off" and st["bytes"] == 2_900_000_000
            assert (await c.post("/v1/gpu/cache/kaggle/delete", headers=H)).status == 202
            st = await settle(c, "kaggle")
            assert st["status"] == "off" and st["bytes"] is None and kag.deleted == ["me/kodama-j-1"]

            for bad in ({"env_cache": {"kaggle": "yes"}}, {"env_cache": {"nvidia": True}}, {"env_cache": True}):
                r = await c.put("/v1/gpu/settings", headers=H, json=bad)
                assert r.status == 400 and (await r.json())["error"]["code"] == "bad_option"
            assert (await c.post("/v1/gpu/cache/nvidia/delete", headers=H)).status == 404
        finally:
            await c.close()

    asyncio.run(go())


def test_record_run():
    gpu_cache.update("kaggle", status="on")
    gpu_cache.record_run("kaggle", {"state": "saved", "bytes": 3_000_000_000})
    c = gpu_cache.get("kaggle")
    assert c["bytes"] == 3_000_000_000 and c["saved_at"]
    gpu_cache.record_run("kaggle", {"state": "skipped", "reason": "not enough free space"})
    assert "space" in gpu_cache.get("kaggle")["message"]
    gpu_cache.update("kaggle", status="off", bytes=None)
    gpu_cache.record_run("kaggle", {"state": "saved", "bytes": 5})  # off: nothing recorded
    assert gpu_cache.get("kaggle")["bytes"] is None
    assert not gpu_cache.enabled("colab") and gpu_cache.update("colab", status="on")["status"] == "unavailable"


# ------------------------------------------------------------------ Kaggle: the stored copy is a kernel source
class Job:
    id, clip_id, options = "j_abc", "clip1", {}


def kaggle_push(monkeypatch, tmp_path, refuse_sources=False):
    pushed = []

    def kg(self, *args, timeout=900):
        if args[:2] == ("kernels", "push"):
            d = Path(args[3])
            meta = json.loads((d / "kernel-metadata.json").read_text())
            pushed.append({"meta": meta, "run": (d / "run.py").read_text()})
            if refuse_sources and meta["kernel_sources"]:
                return 1, "Kernel source not found"
            return 0, "Kernel version 3 successfully pushed"
        if args[:2] == ("datasets", "status"):
            return 0, "ready"
        return 0, ""

    monkeypatch.setattr(remote.KaggleGPU, "kg", kg)
    monkeypatch.setattr(remote.KaggleGPU, "user", lambda self: "me")
    z = tmp_path / "clip1_job.zip"
    z.write_bytes(b"zip")
    return pushed, z


def test_kaggle_attaches_the_stored_copy(monkeypatch, tmp_path):
    pushed, z = kaggle_push(monkeypatch, tmp_path)
    k = remote.KaggleGPU()
    k.start(Job(), z, None)  # off: nothing changes
    assert pushed[-1]["meta"]["kernel_sources"] == [] and "ENV_CACHE" not in pushed[-1]["run"].split("ARGS")[0]
    assert "if False:" in pushed[-1]["run"]

    gpu_cache.update("kaggle", status="on")
    h = k.start(Job(), z, None)  # on, nothing stored yet: this run stores it
    assert pushed[-1]["meta"]["kernel_sources"] == [] and "'ENV_CACHE_OUT': '/kaggle/working/envcache'" in pushed[-1]["run"]
    assert "ENV_CACHE_IN" not in pushed[-1]["run"] and h["env_cache"]
    compile(pushed[-1]["run"], "run.py", "exec")

    gpu_cache.update("kaggle", source="me/kodama-j-other")
    h = k.start(Job(), z, None)
    assert pushed[-1]["meta"]["kernel_sources"] == ["me/kodama-j-other"] and "'ENV_CACHE_IN': '/kaggle/input'" in pushed[-1]["run"]
    assert h["kernel"] == "me/kodama-j-abc"

    # this job's own notebook holds the copy (a re-dub, the rewrite pass): run under the other name, keep it
    gpu_cache.update("kaggle", source="me/kodama-j-abc")
    h = k.start(Job(), z, None)
    assert h["kernel"] == "me/kodama-j-abc-b" and pushed[-1]["meta"]["kernel_sources"] == ["me/kodama-j-abc"]


def test_kaggle_source_gone_runs_without(monkeypatch, tmp_path):
    pushed, z = kaggle_push(monkeypatch, tmp_path, refuse_sources=True)
    gpu_cache.update("kaggle", status="on", source="me/kodama-deleted", bytes=5)
    h = remote.KaggleGPU().start(Job(), z, None)
    assert pushed[-1]["meta"]["kernel_sources"] == [] and "ENV_CACHE_IN" not in pushed[-1]["run"]
    assert gpu_cache.get("kaggle")["source"] is None and h["remote_state"] == "queued"


def test_kaggle_fetch_records_the_stored_copy(monkeypatch, tmp_path):
    gpu_cache.update("kaggle", status="on")

    def outputs(self, h, dest, pattern):
        assert "envcache/state" in pattern
        (dest / "envcache").mkdir(parents=True)
        (dest / "envcache" / "state.json").write_text(json.dumps({"state": "saved", "bytes": 2_900_000_000, "key": "k1"}))
        (dest / "remote_state").write_text("done")

    monkeypatch.setattr(remote.KaggleGPU, "outputs", outputs)
    remote.KaggleGPU().fetch(Job(), {"kernel": "me/kodama-j-abc", "env_cache": True, "remote_state": "finished"}, tmp_path / "dl")
    c = gpu_cache.get("kaggle")
    assert c["source"] == "me/kodama-j-abc" and c["bytes"] == 2_900_000_000 and c["key"] == "k1"
    assert not (tmp_path / "dl" / "envcache").exists()


# ------------------------------------------------------------------ estimates
def test_estimate_counts_a_shorter_setup_with_a_stored_copy(tmp_path):
    from kodama_engine.core import preflight

    base = preflight.speed_for(preflight.DEFAULT_GPU, tmp_path, "kaggle").session_fixed_s
    gpu_cache.update("kaggle", status="on")  # on, nothing stored yet: the next run still installs
    assert preflight.speed_for(preflight.DEFAULT_GPU, tmp_path, "kaggle").session_fixed_s == base
    gpu_cache.update("kaggle", bytes=3_000_000_000)
    short = preflight.speed_for(preflight.DEFAULT_GPU, tmp_path, "kaggle").session_fixed_s
    assert short == base - preflight.ENV_CACHE_SAVES_S
    assert preflight.speed_for(preflight.DEFAULT_GPU, tmp_path, "colab").session_fixed_s == base

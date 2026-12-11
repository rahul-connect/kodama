"""M8c: app lifecycle and resilience (no lost work, smart pause / resume). Fakes only: no network, no GPU, no sleep.

internet (wait, never lost, local steps go on), disk, battery, keep-awake, wake, crash / restart (resume on start),
orphaned remote runs, pause all, the API, and long videos overlapping transfers with GPU work."""
from __future__ import annotations

import asyncio
import json
import os
import time
import zipfile
from pathlib import Path

import pytest

from kodama_engine import server
from kodama_engine.core import lifecycle, parts
from kodama_engine.core import runner as runner_mod
from kodama_engine.core.events import BUS, ErrorInfo
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers import remote
from test_m8b import ExecOnly, FakeJupyter, PartsRemote, fake_results, fake_transfer, long_job  # noqa: F401

S = State
TOKEN = "t" * 32


def offline(monkeypatch, state: dict):
    monkeypatch.setattr(lifecycle, "ONLINE", lambda: state["on"])
    lifecycle.forget_online()


def events_of(kind: str) -> list:
    got = []
    BUS.subscribe(lambda e: e.type == kind and got.append(e.to_dict()))
    return got


# ---------------------------------------------------------------------- internet
class FlakyUpload(PartsRemote):
    """Its upload fails while this computer is offline."""

    def __init__(self, plan, net):
        super().__init__(plan)
        self.net = net

    def start(self, job, job_zip, cache):
        if not self.net["on"]:
            raise remote.GPUProviderError(ErrorInfo("gpu_upload_failed", "The upload to Colab did not finish.", "x"))
        return super().start(job, job_zip, cache)


def test_offline_upload_waits_for_internet_without_fallback_then_goes_on(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    net = {"on": True}
    offline(monkeypatch, net)
    prov = FlakyUpload(["done"] * 5, net)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    store.update(j.id, options={**j.options, "gpu_fallback": ["colab"]})
    warn = events_of("warning")
    net["on"] = False
    lifecycle.forget_online()
    r.run(j.id)
    j2 = store.get(j.id)
    assert j2.state == S.PAUSED and j2.gpu_provider == "kaggle"  # no fallback to another GPU while offline
    assert j2.progress["resume_reason"] == "internet" and j2.progress["notice"]["message"] == "Waiting for internet…"
    assert j2.error is None and not prov.starts and any(w["code"] == "wait_internet" for w in warn)

    eng = server.Engine(TOKEN)
    started = []
    monkeypatch.setattr(eng, "run_job", started.append)
    assert eng.lifecycle_tick()["resumed"] == []  # still offline: stays waiting
    net["on"] = True
    lifecycle.forget_online()
    resumed = events_of("resumed")
    assert eng.lifecycle_tick()["resumed"] == [j.id] and started == [j.id]
    j3 = store.get(j.id)
    assert j3.state == S.WAITING_GPU and "resume_reason" not in j3.progress and "notice" not in j3.progress
    assert resumed[-1]["reason"] == "internet" and "internet is back" in resumed[-1]["message"]
    r.run(j.id)
    assert len(prov.starts) == 5 and imported  # the whole job after the wait


class SlowNet(PartsRemote):
    """Polls fail while offline (a real Colab poll would count them and call the VM lost after 6)."""

    def __init__(self, plan, net):
        super().__init__(plan)
        self.net, self.polls = net, 0

    def poll(self, job, h):
        self.polls += 1
        if self.polls == 3:
            self.net["on"] = False  # the Wi-Fi drops while the GPU works
            lifecycle.forget_online()
            h["poll_failures"] = h.get("poll_failures", 0) + 1
            h["new_log"] = []
            return h
        return super().poll(job, h)


def test_a_remote_run_is_never_lost_while_this_computer_is_offline(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    net = {"on": True}
    offline(monkeypatch, net)
    prov = SlowNet(["done"] * 5, net)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    notices = []
    seen = {"n": 0}

    def wait(s):  # the runner's pause between polls: the internet comes back after a few
        seen["n"] += 1
        notices.append((store.get(j.id).progress.get("notice") or {}).get("message"))
        if seen["n"] == 6:
            net["on"] = True
            lifecycle.forget_online()
        return False

    monkeypatch.setattr(r.stop, "wait", wait)
    seen_events: list = []
    store.bus.subscribe(seen_events.append)
    r.run(j.id)
    assert runner_mod.OFFLINE_NOTICE in notices  # "Waiting for internet… (the GPU keeps working)"
    # online again: a `resumed` event ends the app's warning although the state never changed (v1 final, item 6)
    assert any(e.type == "resumed" and e.job == j.id and e.data.get("reason") == "internet" for e in seen_events)
    assert len(prov.starts) == 5 and imported and store.get(j.id).progress.get("notice") is None
    assert all(h.get("remote_state") != "lost" for h in [store.get(j.id).progress.get("remote") or {}])


class NoDownload(PartsRemote):
    def __init__(self, plan, net):
        super().__init__(plan)
        self.net = net

    def fetch(self, job, h, dest):
        self.net["on"] = False
        lifecycle.forget_online()
        return None


def test_results_that_cannot_be_downloaded_offline_keep_the_run(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    net = {"on": True}
    offline(monkeypatch, net)
    prov = NoDownload(["done"], net)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    r.run(j.id)
    j2 = store.get(j.id)
    assert j2.state == S.PAUSED and j2.progress["resume_reason"] == "internet"
    assert prov.released == 0 and not j2.progress["remote"].get("closed")  # resume re-attaches and downloads again


def test_local_steps_go_on_offline(tmp_path, monkeypatch):
    monkeypatch.setattr(lifecycle, "ONLINE", lambda: False)
    store = Store()
    (tmp_path / "v.mkv").write_bytes(b"")
    j = store.create(str(tmp_path / "v.mkv"), {}, str(tmp_path), "kaggle", "v_full")
    for b in (S.PREPARING, S.WAITING_GPU, S.DUBBING):
        store.transition(j.id, b, "test")
    store.update(j.id, progress={"results_zip": str(tmp_path / "r.zip")})
    r = runner_mod.Runner(store, echo=False)
    ran = []

    def assemble(job, zp):
        ran.append("assemble")
        store.transition(job.id, S.ASSEMBLING, "test")
        store.transition(job.id, S.EVALUATING, "test")
        store.transition(job.id, S.DONE, "test")

    monkeypatch.setattr(r, "do_assemble", assemble)
    assert r.run(j.id).state == S.DONE and ran == ["assemble"]


# ---------------------------------------------------------------------- disk, battery, keep-awake, wake
def working_job(store: Store, tmp_path: Path, state: State = S.PREPARING, name: str = "v"):
    (tmp_path / f"{name}.mkv").write_bytes(b"")
    j = store.create(str(tmp_path / f"{name}.mkv"), {}, str(tmp_path), "kaggle", f"{name}_full")
    path = {S.PREPARING: [S.PREPARING], S.ASSEMBLING: [S.PREPARING, S.ASSEMBLING],
            S.DUBBING: [S.PREPARING, S.WAITING_GPU, S.DUBBING], S.WAITING_GPU: [S.PREPARING, S.WAITING_GPU]}[state]
    for b in path:
        store.transition(j.id, b, "test")
    return store.get(j.id)


@pytest.fixture
def eng(monkeypatch):
    e = server.Engine(TOKEN)
    e.started = []
    monkeypatch.setattr(e, "run_job", e.started.append)
    return e


def test_low_disk_pauses_before_running_out_and_goes_on_with_room(eng, tmp_path, monkeypatch):
    j = working_job(eng.store, tmp_path)
    free = {"gb": 1.5}
    monkeypatch.setattr(lifecycle, "DISK_FREE", lambda p: int(free["gb"] * 1e9))
    assert eng.lifecycle_tick()["paused"] == [j.id]
    j2 = eng.store.get(j.id)
    assert j2.state == S.PAUSED and j2.progress["resume_reason"] == "disk" and j2.resume_state == S.PREPARING
    assert j2.progress["notice"]["message"] == "Paused: needs about 3 GB more free space."
    assert "1.5 GB" in j2.progress["notice"]["details"] and j2.progress["disk_need_gb"] == 3
    free["gb"] = 2.5  # above the pause line, below the go-on line: still waits (no flapping); the words follow
    assert eng.lifecycle_tick()["resumed"] == []
    assert eng.store.get(j.id).progress["notice"]["message"] == "Paused: needs about 2 GB more free space."
    free["gb"] = 40
    assert eng.lifecycle_tick()["resumed"] == [j.id] and eng.store.get(j.id).state == S.PREPARING
    assert not {"notice", "resume_reason", "disk_need_gb"} & set(eng.store.get(j.id).progress)  # nothing left to say


def test_a_job_that_would_start_on_a_full_disk_waits_instead_of_failing(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    store.transition(j.id, S.PAUSED, "test")
    store.transition(j.id, S.QUEUED, "test")
    monkeypatch.setattr(runner_mod, "low_disk", lambda job: ErrorInfo("disk_low", "Only 1.0 GB is free.", "x"))
    j2 = r.run(j.id)
    assert j2.state == S.PAUSED and j2.progress["resume_reason"] == "disk" and j2.error is None


def test_battery_pause_is_a_setting_and_only_for_local_work(eng, tmp_path, monkeypatch):
    local = working_job(eng.store, tmp_path, S.ASSEMBLING, "a")
    gpu = working_job(eng.store, tmp_path, S.DUBBING, "b")
    bat = {"percent": 15, "charging": False}
    monkeypatch.setattr(lifecycle, "BATTERY", lambda: dict(bat))
    assert lifecycle.settings() == {"resume_on_start": True, "battery_pause": False}  # the defaults
    assert eng.lifecycle_tick()["paused"] == []  # off by default
    lifecycle.save_settings({"battery_pause": True})
    assert eng.lifecycle_tick()["paused"] == [local.id]
    assert eng.store.get(gpu.id).state == S.DUBBING  # the GPU works elsewhere; watching it costs nothing
    assert eng.store.get(local.id).progress["resume_reason"] == "battery"
    bat["charging"] = True
    assert eng.lifecycle_tick()["resumed"] == [local.id] and eng.store.get(local.id).state == S.ASSEMBLING
    with pytest.raises(ValueError):
        lifecycle.save_settings({"battery_pause": "yes"})


def test_battery_probe_reads_pmset(monkeypatch):
    out = "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t18%; discharging; 1:02 remaining present: true\n"
    monkeypatch.setattr(lifecycle.sys, "platform", "darwin")
    monkeypatch.setattr(lifecycle.subprocess, "run", lambda *a, **k: type("R", (), {"stdout": out})())
    b = lifecycle._battery()
    assert b == {"percent": 18, "charging": False} and lifecycle.battery_low(b)
    out = "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t18%; charging; 1:02 remaining\n"
    assert lifecycle._battery()["charging"] and not lifecycle.battery_low(lifecycle._battery())
    out = "Now drawing from 'AC Power'\n"  # a desktop Mac: no battery, never paused
    assert lifecycle._battery() is None and lifecycle.battery_ok(None)


def test_keep_awake_only_while_a_job_works(eng, tmp_path):
    assert eng.lifecycle_tick() and not eng.awake.held
    j = working_job(eng.store, tmp_path, S.DUBBING)
    eng.lifecycle_tick()
    assert eng.awake.held
    eng.store.pause(j.id)
    eng.lifecycle_tick()
    assert not eng.awake.held


def test_real_keep_awake_uses_caffeinate_idle_only(monkeypatch):
    calls = []

    class P:
        def __init__(self, argv, **kw):
            calls.append(argv)

        def terminate(self):
            calls.append("terminated")

    monkeypatch.setattr(lifecycle.sys, "platform", "darwin")
    monkeypatch.setattr(lifecycle.subprocess, "Popen", P)
    a = lifecycle.Awake()
    a.hold()
    a.hold()
    a.release()
    assert calls == [["caffeinate", "-i", "-w", str(os.getpid())], "terminated"]  # -i: idle sleep only (lid still sleeps)


def test_after_sleep_remote_runs_are_followed_again(eng, tmp_path, monkeypatch):
    j = working_job(eng.store, tmp_path, S.DUBBING)
    eng.store.update(j.id, progress={"remote": {"provider": "kaggle", "kernel": "k1"}})
    monkeypatch.setattr(eng.clock, "slept", lambda expected=0: 0.0)
    eng.lifecycle_tick()
    assert eng.started == []
    monkeypatch.setattr(eng.clock, "slept", lambda expected=0: 3600.0)
    assert eng.lifecycle_tick()["woke_s"] == 3600 and eng.started == [j.id]


def test_wake_clock_sees_a_jump():
    c = lifecycle.WakeClock()
    assert c.slept(10) == 0.0
    c.wall -= 900  # the wall clock went on for 15 min while the monotonic clock stood still
    assert c.slept(10) >= 890


# ---------------------------------------------------------------------- crash / power loss / restart
def crashed(store: Store, tmp_path: Path) -> tuple:
    a = working_job(store, tmp_path, S.PREPARING, "a")
    store.update(a.id, owner_pid=999_999_999)  # its engine is gone
    b = working_job(store, tmp_path, S.WAITING_GPU, "b")  # waiting for its GPU, no run yet: nobody drives it
    c = working_job(store, tmp_path, S.DUBBING, "c")
    store.update(c.id, progress={"remote": {"provider": "kaggle", "kernel": "k9"}})  # re-attached, not paused
    d = working_job(store, tmp_path, S.PREPARING, "d")
    store.update(d.id, owner_pid=999_999_999)
    store.transition(d.id, S.PAUSED, "paused")  # the user had paused it
    store.recover_stale()
    return a, b, c, d


def test_after_a_crash_jobs_continue_by_themselves(eng, tmp_path):
    a, b, c, d = crashed(eng.store, tmp_path)
    resumed = events_of("resumed")
    up = eng.start_up()
    assert sorted(up["resumed"]) == sorted([a.id, b.id]) and sorted(eng.started) == sorted([a.id, b.id])
    assert eng.store.get(a.id).state == S.PREPARING and eng.store.get(b.id).state == S.WAITING_GPU
    assert eng.store.get(d.id).state == S.PAUSED  # paused by the user: stays paused
    assert {e["reason"] for e in resumed} == {"restart"}


def test_a_job_stopped_by_a_crash_long_ago_is_not_started_by_itself(eng, tmp_path):
    a = working_job(eng.store, tmp_path, S.PREPARING, "a")
    eng.store.update(a.id, owner_pid=999_999_999)
    eng.store.recover_stale()
    with eng.store.tx() as db:
        db.execute("UPDATE history SET ts = ts - ? WHERE job_id = ?", (4 * 86400, a.id))
    assert eng.start_up() == {"resumed": [], "paused": []} and eng.store.get(a.id).state == S.PAUSED


def test_after_a_crash_jobs_show_paused_resume_when_the_setting_is_off(eng, tmp_path):
    lifecycle.save_settings({"resume_on_start": False})
    a, b, c, d = crashed(eng.store, tmp_path)
    up = eng.start_up()
    assert up["resumed"] == [] and eng.started == []
    for x in (a, b):
        j = eng.store.get(x.id)
        assert j.state == S.PAUSED and j.progress["resume_reason"] == "restart"
        assert j.progress["notice"]["message"].startswith("Paused: Kodama was stopped")
    assert eng.store.get(c.id).state == S.DUBBING


# ---------------------------------------------------------------------- orphaned remote runs
class FakeColab(remote.ColabGPU):
    def __init__(self, running: list[str], state: str = "done", zp: Path | None = None):
        self.running, self.state, self.zp, self.stopped = list(running), state, zp, []

    def exe(self):
        return "colab"

    def sessions(self):
        return list(self.running)

    def poll(self, job, h):
        h["remote_state"], h["new_log"] = self.state, []
        return h

    def fetch(self, job, h, dest):
        return fake_results(self.zp, dest) if self.zp else None

    def release(self, job, h):
        self.stopped.append(h["session"])

    def balance(self):
        return None


def test_orphaned_runs_are_collected_or_stopped(eng, tmp_path, monkeypatch):
    data = tmp_path / "data"
    (data / "output").mkdir(parents=True)
    monkeypatch.setattr(runner_mod, "DATA_ROOT", data)
    from test_m8b import fake_package

    zp = fake_package(data / "output")
    paused = working_job(eng.store, tmp_path, S.DUBBING, "p")
    r = runner_mod.Runner(eng.store, echo=False)
    pz, rid, key = parts.package(zp, r.remote_dir(paused), paused.id, 0)
    eng.store.update(paused.id, progress={"remote": {"provider": "colab", "session": "kodama-j-p", "part": 0,
                                                     "parts": 5, "rid": rid, "part_key": key, "attempt": 1}})
    eng.store.pause(paused.id)
    failed = working_job(eng.store, tmp_path, S.DUBBING, "f")
    eng.store.update(failed.id, progress={"remote": {"provider": "colab", "session": "kodama-j-f"}})
    eng.store.cancel(failed.id)
    live = working_job(eng.store, tmp_path, S.DUBBING, "l")
    eng.store.update(live.id, progress={"remote": {"provider": "colab", "session": "kodama-j-l"}})
    colab = FakeColab(["kodama-j-p", "kodama-j-f", "kodama-j-l", "kodama-j-gone", "my-own-notebook"], zp=pz)
    monkeypatch.setattr(gpus, "get", lambda pid: colab)
    out = eng.orphans()
    assert out["collected"] == [paused.id] and parts.finished(r.remote_dir(paused), 0, key)  # Resume won't redo it
    assert sorted(colab.stopped) == ["kodama-j-f", "kodama-j-gone", "kodama-j-p"]  # never a session a job follows
    assert eng.store.get(paused.id).progress["remote"]["closed"] and eng.store.get(paused.id).state == S.PAUSED
    assert not eng.store.get(live.id).progress["remote"].get("closed")


def test_a_still_running_run_of_a_paused_job_is_left_going(eng, tmp_path, monkeypatch):
    j = working_job(eng.store, tmp_path, S.DUBBING)
    eng.store.update(j.id, progress={"remote": {"provider": "colab", "session": "kodama-j-x"}})
    eng.store.pause(j.id)
    colab = FakeColab(["kodama-j-x"], state="dubbing")
    monkeypatch.setattr(gpus, "get", lambda pid: colab)
    assert eng.orphans() == {"collected": [], "stopped": []} and colab.stopped == []


def test_colab_session_list_is_parsed_for_our_names_only(monkeypatch):
    g = remote.ColabGPU()
    monkeypatch.setattr(g, "exe", lambda: "colab")
    monkeypatch.setattr(g, "colab", lambda *a, **k: (0, "NAME  STATE\nkodama-j-1a2b3c  running\nmine  running\nkodama-warm idle\n"
                                                         "other-j-old  running\n"))
    assert g.sessions() == ["kodama-j-1a2b3c", "kodama-warm"]
    monkeypatch.setattr(g, "colab", lambda *a, **k: (0, "Please authorize colab-cli: https://…"))
    assert g.sessions() == []


# ---------------------------------------------------------------------- pause all + API
def test_pause_all_stops_everything_until_the_user_resumes(eng, tmp_path):
    a = working_job(eng.store, tmp_path, S.PREPARING, "a")
    b = working_job(eng.store, tmp_path, S.DUBBING, "b")
    c = working_job(eng.store, tmp_path, S.PREPARING, "c")
    eng.store.update(c.id, progress={"resume_reason": "internet", "notice": {"message": "Waiting for internet…"}})
    eng.store.pause(c.id)
    assert sorted(eng.pause_all()) == sorted([a.id, b.id, c.id])
    assert all(eng.store.get(x.id).state == S.PAUSED for x in (a, b, c))
    assert "resume_reason" not in eng.store.get(c.id).progress  # never continues by itself now
    assert eng.lifecycle_tick()["resumed"] == []


def test_lifecycle_api(tmp_path, monkeypatch):
    from aiohttp.test_utils import TestClient, TestServer

    H = {"Authorization": f"Bearer {TOKEN}"}

    async def go():
        e = server.Engine(TOKEN)
        monkeypatch.setattr(e, "run_job", lambda jid: None)
        c = TestClient(TestServer(server.make_app(e)))
        await c.start_server()
        try:
            got = await (await c.get("/v1/lifecycle", headers=H)).json()
            assert got["settings"] == {"resume_on_start": True, "battery_pause": False}
            assert got["online"] is True and got["battery"] is None and got["disk_free_gb"] == 500.0
            put = await c.put("/v1/lifecycle", headers=H, json={"battery_pause": True, "resume_on_start": False})
            assert (await put.json())["settings"] == {"resume_on_start": False, "battery_pause": True}
            bad = await c.put("/v1/lifecycle", headers=H, json={"battery_pause": 3})
            assert bad.status == 400 and (await bad.json())["error"]["code"] == "bad_option"
            j = working_job(e.store, tmp_path, S.DUBBING)
            e.store.update(j.id, progress={"activity": {"kind": "uploading", "part": 2, "of": 9}})
            assert (await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json())["activity"] == \
                {"kind": "uploading", "part": 2, "of": 9}
            out = await (await c.post("/v1/jobs/pause-all", headers=H)).json()
            assert out == {"paused": [j.id]} and e.store.get(j.id).state == S.PAUSED
        finally:
            await c.close()

    asyncio.run(go())


# ---------------------------------------------------------------------- long videos: overlap
class Overlap(PartsRemote):
    """Parts on one session: the next package is sent while a part dubs; finished parts download meanwhile."""

    def __init__(self, plan):
        super().__init__(plan)
        self.log: list[tuple] = []

    def start(self, job, job_zip, cache):
        self.log.append(("start", Path(job_zip).name))
        return {**super().start(job, job_zip, cache), "session": "kodama-j-x"}

    def poll(self, job, h):
        h = super().poll(job, h)
        if h["remote_state"] == "dubbing":
            time.sleep(0.15)  # the GPU works for a moment: the staging thread runs meanwhile
        return h

    def stage(self, session, local):
        self.log.append(("stage", Path(local).name))
        return True

    def park(self, job, h):
        self.log.append(("park", job.clip_id))
        return {"dir": "/content/done/x"}

    def fetch_parked(self, job, h, parked, dest, cache):
        time.sleep(0.2)
        self.log.append(("fetched", job.clip_id))
        return fake_results(Path(h["zip"]), dest)

    def release(self, job, h):
        self.log.append(("release",))
        super().release(job, h)


def test_long_video_uploads_the_next_part_and_downloads_finished_ones_while_the_gpu_works(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    prov = Overlap(["done"] * 5)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    seen = []
    orig = r.activity
    monkeypatch.setattr(r, "activity", lambda jid, kind, part=None, **kw: (
        kind and seen.append((kind, part["index"] + 1 if part else None)), orig(jid, kind, part, **kw))[1])
    r.run(j.id)
    log = prov.log
    names = [f"{j.id}_p{k:02d}_job.zip" for k in range(1, 6)]
    for k in range(1, 5):  # part k+1 is sent while part k dubs (before part k ends)
        assert log.index(("stage", names[k])) < log.index(("start", names[k]))
    assert [x for x in log if x[0] == "park"] == [("park", f"{j.id}_p{k:02d}") for k in range(1, 5)]
    assert log.index(("release",)) > max(i for i, x in enumerate(log) if x[0] == "fetched")  # never cut off
    assert ("uploading", 2) in seen and ("uploading", 5) in seen and ("downloading", 1) in seen
    rep = json.loads(zipfile.ZipFile(imported[-1]).read("results/report.json"))
    assert not rep["partial"] and len(rep["chunks"]) == 15
    assert all(parts.finished(r.remote_dir(j), k, parts.package(zp, r.remote_dir(j), j.id, k)[2]) for k in range(5))
    assert store.get(j.id).progress.get("activity") is None


def test_a_staged_package_is_taken_on_the_runtime_without_sending_it_again(tmp_path, monkeypatch):
    pkg = tmp_path / "j_abc_p02_job.zip"
    pkg.write_bytes(os.urandom(2_500_000))
    srv = FakeJupyter()
    g = remote.ColabGPU()
    monkeypatch.setattr(g, "transfer", fake_transfer(srv))
    monkeypatch.setattr(g, "colab", ExecOnly(srv))
    assert g.stage("kodama-j-abc", pkg)
    assert bytes(srv.fs["content/next/j_abc_p02_job.zip"]) == pkg.read_bytes()
    sent = len(srv.chunks)
    g.upload("kodama-j-abc", pkg, "/content/j_abc_p02_job.zip", "uploading the video")
    assert len(srv.chunks) == sent  # moved into place on the runtime, not uploaded twice
    assert bytes(srv.fs["content/j_abc_p02_job.zip"]) == pkg.read_bytes() and "content/next/j_abc_p02_job.zip" not in srv.fs
    g.upload("kodama-j-abc", pkg, "/content/again.zip", "uploading the video")  # not staged: sent normally
    assert len(srv.chunks) > sent


def test_a_parked_part_downloads_from_the_runtime_and_is_cleaned_up(tmp_path, monkeypatch):
    srv = FakeJupyter()
    srv.fs["content/out/j_abc_p01_results.zip"] = bytearray(b"PK\x05\x06" + b"\0" * 18)  # an empty zip
    g = remote.ColabGPU()
    monkeypatch.setattr(g, "transfer", fake_transfer(srv))
    monkeypatch.setattr(g, "colab", ExecOnly(srv))
    job = type("J", (), {"clip_id": "j_abc_p01"})()
    parked = g.park(job, {"session": "s"})
    assert parked and parked["results"] == "/content/done/j_abc_p01/j_abc_p01_results.zip"
    assert "content/done/j_abc_p01/j_abc_p01_results.zip" in srv.fs and "content/out/j_abc_p01_results.zip" not in srv.fs
    got = g.fetch_parked(job, {"session": "s"}, parked, tmp_path / "dl", tmp_path / "cache.tgz")
    assert got and zipfile.is_zipfile(got) and not any(k.startswith("content/done/") for k in srv.fs)

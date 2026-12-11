"""M1: state machine, job store persistence, events, usage meter, GPU providers. No GPU."""

from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from kodama_engine.core.events import EventBus
from kodama_engine.core.states import STAGES, TRANSITIONS, InvalidTransition, State
from kodama_engine.core.store import Store
from kodama_engine.core.usage import Meter, period_start
from kodama_engine.providers import gpu as gpus

S = State


@pytest.fixture
def store(home):
    s = Store(home / "jobs.db", bus=EventBus())
    yield s
    s.close()


def walk(store, jid, *states):
    for st in states:
        store.transition(jid, st)


def test_happy_path(store):
    j = store.create("/v/ep1.mkv", {"full": True})
    assert j.state == S.QUEUED and j.id.startswith("j_")
    walk(store, j.id, *STAGES[1:])
    assert store.get(j.id).state == S.DONE
    assert [h["to_state"] for h in store.history(j.id)] == [s.value for s in STAGES]


@pytest.mark.parametrize("src,dst", [(S.QUEUED, S.DUBBING), (S.QUEUED, S.DONE), (S.PREPARING, S.DUBBING),
                                     (S.WAITING_GPU, S.DONE), (S.EVALUATING, S.QUEUED), (S.FAILED, S.EVALUATING)])
def test_invalid_transitions(store, src, dst):
    j = store.create("/v/ep.mkv")
    path = {S.QUEUED: [], S.PREPARING: [S.PREPARING], S.WAITING_GPU: [S.PREPARING, S.WAITING_GPU],
            S.EVALUATING: [S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING], S.FAILED: [S.FAILED]}[src]
    walk(store, j.id, *path)
    with pytest.raises(InvalidTransition):
        store.transition(j.id, dst)
    assert store.get(j.id).state == src  # unchanged


def test_done_is_final_and_every_state_has_rules():
    assert TRANSITIONS[S.DONE] == {S.QUEUED}  # only a re-dub (M3) reopens a finished job
    assert set(TRANSITIONS) == set(State)


def test_pause_resume_returns_to_same_state(store):
    j = store.create("/v/ep.mkv")
    walk(store, j.id, S.PREPARING, S.WAITING_GPU)
    p = store.pause(j.id)
    assert p.state == S.PAUSED and p.resume_state == S.WAITING_GPU
    again = store.pause(j.id)  # already paused: nothing happens (never an error that could fail the job)
    assert again.state == S.PAUSED and again.resume_state == S.WAITING_GPU
    r = store.resume(j.id)
    assert r.state == S.WAITING_GPU and r.resume_state is None


def test_cancel_and_restart(store):
    j = store.create("/v/ep.mkv")
    walk(store, j.id, S.PREPARING)
    c = store.cancel(j.id)
    assert c.state == S.FAILED and c.error["code"] == "cancelled" and c.error["action"]
    q = store.transition(j.id, S.QUEUED)
    assert q.state == S.QUEUED and q.error is None


def test_partial_can_continue(store):
    j = store.create("/v/ep.mkv")
    walk(store, j.id, S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.PARTIAL, S.DUBBING, S.ASSEMBLING,
         S.EVALUATING, S.DONE)


def test_expect_guards_against_concurrent_pause(store):
    j = store.create("/v/ep.mkv")
    walk(store, j.id, S.PREPARING)
    store.pause(j.id)  # e.g. from another process while prepare runs
    with pytest.raises(InvalidTransition):  # paused -> waiting_gpu is allowed, but not as "preparing finished"
        store.transition(j.id, S.WAITING_GPU, expect=S.PREPARING)


def test_jobs_survive_restart(home):
    s1 = Store(home / "jobs.db", bus=EventBus())
    j = s1.create("/v/ep2.mkv", {"full": False, "start": "13:30", "duration": 80}, "/out", "manual", "ep2_1330")
    walk(s1, j.id, S.PREPARING, S.WAITING_GPU)
    s1.update(j.id, progress={"chunk": 2, "chunks": 8})
    s1.close()
    s2 = Store(home / "jobs.db", bus=EventBus())  # a new process
    k = s2.get(j.id)
    assert (k.state, k.options["start"], k.output_dir, k.clip_id, k.progress["chunk"]) == \
        (S.WAITING_GPU, "13:30", "/out", "ep2_1330", 2)
    assert [h["to_state"] for h in s2.history(j.id)] == ["queued", "preparing", "waiting_gpu"]
    assert [e["state"] for e in s2.events(j.id) if e["type"] == "state"] == ["queued", "preparing", "waiting_gpu"]
    assert s2.find(j.id[:5]).id == j.id
    s2.close()


def test_crashed_step_is_paused_on_restart(home):
    s1 = Store(home / "jobs.db", bus=EventBus())
    j = s1.create("/v/ep.mkv")
    s1.transition(j.id, S.PREPARING, owner_pid=999_999_999)  # a process that no longer exists
    alive = s1.create("/v/ep3.mkv")
    import os
    s1.transition(alive.id, S.PREPARING, owner_pid=os.getpid())
    s1.close()
    s2 = Store(home / "jobs.db", bus=EventBus())
    rec = s2.recover_stale()
    assert [r.id for r in rec] == [j.id]
    assert s2.get(j.id).state == S.PAUSED and s2.get(j.id).resume_state == S.PREPARING
    assert s2.get(alive.id).state == S.PREPARING
    assert s2.resume(j.id).state == S.PREPARING


def test_event_bus_shapes(store):
    got = []
    store.bus.subscribe(got.append)
    store.bus.subscribe(lambda e: 1 / 0)  # a broken listener does not stop anything
    j = store.create("/v/ep.mkv")
    store.bus.progress(j.id, "dubbing", 3, 8, 1840.4)
    store.cancel(j.id)
    d = [e.to_dict() for e in got]
    assert d[0]["type"] == "state" and d[0]["state"] == "queued"
    assert {k: d[1][k] for k in ("stage", "chunk", "chunks", "eta_s")} == {"stage": "dubbing", "chunk": 3, "chunks": 8, "eta_s": 1840}
    err = next(x for x in d if x["type"] == "error")["error"]
    assert set(err) == {"code", "message", "action"}


def test_usage_meter(home):
    m = Meter(home / "jobs.db")
    now = time.time()
    m.record("llm", "gemini-3.8-flash", 3)
    m.record("llm", "gemini-3.8-flash", 1, ts=now - 3 * 86400)  # not today
    m.record("llm", "groq/openai/gpt-oss-120b", 2)
    assert m.llm_today("gemini-3.8-flash") == 3
    assert m.llm_limit("gemini-3.5-flash-lite") == 1000 and m.llm_limit("groq/openai/gpt-oss-120b") == 1000
    assert m.llm_left(["gemini-3.8-flash", "groq/openai/gpt-oss-120b"]) == 247 + 998
    week0, month0 = period_start("week", now), period_start("month", now)
    m.record_gpu("kaggle", 2.0, "Tesla P100", ts=week0 + 60)
    m.record_gpu("kaggle", 4.0, "Tesla P100", ts=week0 - 3600)  # last week
    assert m.gpu_hours("kaggle", "week") == 2.0 and m.gpu_left("kaggle") == 28.0  # 30 h a week
    assert m.quota_text("kaggle") == "2.0 of 30 hours used this week"
    # Colab Pro: 100 compute units a month, T4 1.8 units/h; manual uses the same account
    m.record_gpu("manual", 10.0, "Tesla T4", ts=month0 + 60)
    m.record_gpu("colab", 5.0, "NVIDIA L4", ts=month0 + 120)
    m.record_gpu("colab", 50.0, "Tesla T4", ts=month0 - 3600)  # last month
    assert m.gpu_used("colab") == pytest.approx(18.0 + 8.5) and m.gpu_used("manual") == m.gpu_used("colab")
    assert m.gpu_left("manual") == pytest.approx(73.5)
    assert m.gpu_left_hours("colab", "Tesla T4") == pytest.approx(73.5 / 1.8)
    assert m.gpu_left_hours("colab", "Some New GPU") == pytest.approx(73.5 / 2.0)
    assert m.gpu_hours("colab", "month") == pytest.approx(15.0)
    assert m.gpu_left_hours("local_nvidia") is None


def test_limits_file_is_editable(home):
    m = Meter()
    m.llm_limit("gemini-x")  # writes limits.json with the defaults
    p = home / "limits.json"
    d = json.loads(p.read_text())
    d["llm_requests_per_day"]["gemini-x"] = 7
    p.write_text(json.dumps(d))
    assert m.llm_limit("gemini-x") == 7 and m.llm_limit("gemini-y") == 250


def test_gpu_provider_stubs(store):
    p = gpus.get("local_nvidia")  # M7d: "This computer" (old id); a fresh app-data folder has no voice tools
    assert p.id == "local" and p.status()["status"] == "unavailable"
    with pytest.raises(gpus.GPUProviderError) as e:
        p.check()
    assert e.value.err.code == "gpu_unavailable" and e.value.err.action
    for pid in ("colab", "kaggle"):  # their CLI tools are hidden from the tests
        assert gpus.get(pid).status()["status"] == "unavailable"
    assert gpus.get("manual").status()["status"] == "ready"
    with pytest.raises(gpus.GPUProviderError):
        gpus.get("nope")


def test_gpu_hours_counted_once(home, store):
    j = store.create("/v/ep.mkv")
    m = Meter(home / "jobs.db")
    rep = {"clip_id": "c", "sessions": [{"gpu": "Tesla T4", "minutes": 60.0}]}
    assert gpus.record_gpu_hours(m, "manual", j, rep) == 1.0
    rep["sessions"].append({"gpu": "Tesla T4", "minutes": 30.0})  # the next import of the same clip
    assert gpus.record_gpu_hours(m, "manual", j, rep) == 0.5
    assert m.gpu_hours("manual", "month") == 1.5 and m.gpu_used("colab") == pytest.approx(1.5 * 1.8)

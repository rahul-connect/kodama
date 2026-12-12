"""M6b GPU fixes: a Colab job waits for this app's other Colab run and reuses its session (no fallback to
Kaggle), Kaggle → "Move to Colab", short fallback notices with the details apart, the `waiting` flag."""

from __future__ import annotations

import shutil
import threading
import time

from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine.core import colab_share
from kodama_engine.core import runner as runner_mod
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers.gpu import GPUProviderError
from kodama_engine.core.events import ErrorInfo


class FakeColab(FakeRemote):
    """Like Colab: one runtime per account; a second `new` is refused (precondition failed)."""

    def __init__(self, plans, slow: float = 0.15):
        super().__init__("colab", plans)
        self.active: set[str] = set()
        self.reused: list[str | None] = []
        self.slow = slow

    def start(self, job, job_zip, cache, reuse=None):
        if not reuse and self.active:
            raise GPUProviderError(ErrorInfo("gpu_unavailable", "Colab refused a new GPU: another runtime is running.", "…"))
        h = super().start(job, job_zip, cache)
        h["session"] = reuse or f"kodama-{job.id}"
        self.active.add(h["session"])
        self.reused.append(reuse)
        return h

    def poll(self, job, h):
        time.sleep(self.slow)
        return super().poll(job, h)

    def release(self, job, h):
        self.released += 1
        self.active.discard(h.get("session"))


def test_second_colab_job_waits_and_reuses_the_session(setup, monkeypatch):  # noqa: F811
    store, use = setup
    monkeypatch.setattr(colab_share, "WAIT_S", 0.05)
    colab = FakeColab([["setup", *["dubbing"] * 60, "done"], ["setup", "dubbing", "done"]])
    kaggle = FakeRemote("kaggle", [["setup", "dubbing", "done"]])
    monkeypatch.setitem(gpus.PROVIDERS, "kaggle", lambda: kaggle)
    a, r = use(colab)
    src = a.file
    other = src.replace(".mkv", "_b.mkv")
    shutil.copy(src, other)
    b = store.create(other, {"full": True, "evaluate": False, "gpu_fallback": ["kaggle"]}, None, "colab",
                     runner_mod.clip_id_for(other, {"full": True}))

    ta = threading.Thread(target=lambda: runner_mod.Runner(Store(), echo=False).run(a.id))
    ta.start()
    end = time.time() + 60
    while not (store.get(a.id).progress.get("remote") or {}).get("session") and time.time() < end:
        time.sleep(0.05)
    seen = []
    tb = threading.Thread(target=lambda: runner_mod.Runner(Store(), echo=False).run(b.id))
    tb.start()
    while tb.is_alive() and time.time() < end:
        n = (store.get(b.id).progress.get("notice") or {}).get("message")
        if n:
            seen.append(n)
        time.sleep(0.05)
    ta.join(30)
    tb.join(30)
    assert store.get(a.id).state == State.DONE and store.get(b.id).state == State.DONE
    assert store.get(b.id).gpu_provider == "colab" and kaggle.starts == []  # no fallback: Colab was only busy
    assert any(s.startswith("Waiting for Colab") for s in seen)
    assert colab.reused == [None, f"kodama-{a.id}"]  # the same session, set up once
    assert colab.active == set() and colab.released == 1  # handed over once, closed once at the end
    assert not (store.get(b.id).progress.get("notice") or {}).get("message", "").startswith("Waiting")


def test_fallback_when_colab_itself_cannot_run_has_a_short_notice(setup, monkeypatch):  # noqa: F811
    store, use = setup

    class NoQuota(FakeRemote):
        def start(self, job, job_zip, cache, reuse=None):
            raise GPUProviderError(ErrorInfo("gpu_quota_exhausted", "Colab says your compute units / usage limit are "
                                             "used up.", "Wait for the monthly units or buy more."))

    kaggle = FakeRemote("kaggle", [["setup", "dubbing", "done"]])
    monkeypatch.setitem(gpus.PROVIDERS, "kaggle", lambda: kaggle)
    j, r = use(NoQuota("colab", []))
    store.update(j.id, options={**j.options, "gpu_fallback": ["kaggle"]})
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE and j.gpu_provider == "kaggle"
    assert j.progress["notice"] == {"message": "Colab has no quota left, so it runs on Kaggle.",
                                    "details": "Fake remote: Colab says your compute units / usage limit are used up. "
                                               "Wait for the monthly units or buy more."}
    assert runner_mod.fallback_line("colab", "kaggle", "gpu_unavailable") == "Colab had no GPU free, so it runs on Kaggle."
    assert runner_mod.fallback_line("kaggle", "manual", "x") == "Kaggle could not run this job, so you run the notebook."


def test_move_from_the_kaggle_queue_to_colab(setup, monkeypatch):  # noqa: F811
    store, use = setup
    colab = FakeColab([["setup", "dubbing", "done"]], slow=0)
    monkeypatch.setitem(gpus.PROVIDERS, "colab", lambda: colab)

    class Queued(FakeRemote):
        def poll(self, job, h):
            time.sleep(0.05)
            h["remote_state"], h["new_log"] = "queued", []
            return h

    kaggle = Queued("kaggle", [[]])
    j, r = use(kaggle)
    t = threading.Thread(target=lambda: runner_mod.Runner(Store(), echo=False).run(j.id))
    t.start()
    end = time.time() + 60
    while not store.get(j.id).progress.get("remote") and time.time() < end:
        time.sleep(0.05)
    cur = store.get(j.id)
    assert colab_share.move_offer(cur, True, store) is None  # not waited long enough yet
    h = cur.progress["remote"]
    store.update(j.id, progress={**cur.progress, "remote": {**h, "started": time.time() - 20 * 60}})
    assert colab_share.move_offer(store.get(j.id), True, store) == "colab"
    assert colab_share.move_offer(store.get(j.id), False, store) is None  # Colab not usable: no offer
    store.update(j.id, gpu_provider="colab")  # what POST /move does
    t.join(60)
    j = store.get(j.id)
    assert j.state == State.DONE and j.gpu_provider == "colab" and kaggle.released == 1
    assert j.progress["gpu_tried"] == ["kaggle"]


# ------------------------------------------------------------------ M6c: queue places, run order, Kaggle in parallel
def _waiting(store, path, since, gpu="colab", **opts):
    j = store.create(path, {"full": True, "evaluate": False, "duration": 90.0, **opts}, None, gpu,
                     runner_mod.clip_id_for(path, {"full": True}))
    for to in (State.PREPARING, State.WAITING_GPU):
        store.transition(j.id, to)
    return store.update(j.id, progress={"colab_since": since, "colab_ping": time.time()})


def test_places_and_run_order_follow_the_colab_line(setup):  # noqa: F811
    from kodama_engine import server  # noqa: PLC0415

    store, _ = setup
    now = time.time()
    hold = _waiting(store, "/v/a.mkv", now - 300)
    store.transition(hold.id, State.DUBBING)
    store.update(hold.id, progress={"remote": {"provider": "colab", "session": "s1"}})
    late = _waiting(store, "/v/c.mkv", now - 10)  # created first, but joined the line last
    early = _waiting(store, "/v/b.mkv", now - 100)
    queued = store.create("/v/d.mkv", {"full": True}, None, "colab", "d_full")
    assert colab_share.first_waiting(store) == early.id
    assert colab_share.place(store, store.get(early.id)) == {"provider": "colab", "place": 1, "label": "Next on Colab"}
    assert colab_share.place(store, store.get(late.id))["label"] == "2nd in queue"
    assert colab_share.place(store, store.get(hold.id)) is None
    assert [colab_share.ordinal(n) for n in (3, 4, 11, 22)] == ["3rd", "4th", "11th", "22nd"]
    eng = server.Engine.__new__(server.Engine)
    eng.store = store
    orders = server.run_orders(eng)
    assert sorted(orders, key=orders.get) == [hold.id, early.id, late.id, queued.id]
    # a waiting job whose runner stopped looking does not hold up the line
    store.update(early.id, progress={**store.get(early.id).progress, "colab_ping": now - 600})
    assert colab_share.first_waiting(store) == late.id


def test_expected_wait_adds_the_holder_and_the_jobs_ahead(setup):  # noqa: F811
    store, _ = setup
    now = time.time()
    hold = _waiting(store, "/v/a.mkv", now - 300)
    store.update(hold.id, progress={"colab_claim": now})
    b = _waiting(store, "/v/b.mkv", now - 100)
    c = _waiting(store, "/v/c.mkv", now - 10)
    w = colab_share.expected_wait(store, c.id, lambda j: 600.0, lambda j: 1500.0)
    assert w == 1500.0 + 600.0  # the holder's rest + b
    assert colab_share.expected_wait(store, b.id, lambda j: 600.0, lambda j: 1500.0) == 1500.0
    assert colab_share.expected_wait(store, b.id, lambda j: 600.0, lambda j: None) is None


def test_go_parallel_rules(setup):  # noqa: F811
    store, _ = setup
    long_video = _waiting(store, "/v/long.mkv", time.time(), gpu_fallback=["kaggle"], duration=1400.0)
    short = _waiting(store, "/v/short.mkv", time.time(), gpu_fallback=["kaggle"])
    off = _waiting(store, "/v/off.mkv", time.time(), gpu_fallback=["kaggle"], duration=1400.0, kaggle_parallel=False)
    assert colab_share.go_parallel(long_video, 2400, True, store)
    assert not colab_share.go_parallel(long_video, 1200, True, store)  # a short wait: stay
    assert not colab_share.go_parallel(long_video, 2400, False, store)  # Kaggle not set up
    assert not colab_share.go_parallel(short, 2400, True, store)  # short clips wait for Colab
    assert not colab_share.go_parallel(off, 2400, True, store)  # the setting is off
    other = _waiting(store, "/v/k.mkv", time.time(), gpu="kaggle")
    assert other.gpu_provider == "kaggle"
    assert not colab_share.go_parallel(long_video, 2400, True, store)  # Kaggle is busy with another job


def test_a_long_wait_runs_the_next_job_on_kaggle_at_the_same_time(setup, monkeypatch):  # noqa: F811
    store, use = setup
    monkeypatch.setattr(colab_share, "WAIT_S", 0.05)
    monkeypatch.setattr(colab_share, "SHORT_VIDEO_S", 1.0)  # the test clip is 12 s
    colab = FakeColab([["setup", *["dubbing"] * 300, "done"]], slow=0.05)
    kaggle = FakeRemote("kaggle", [["setup", "dubbing", "done"]])
    monkeypatch.setitem(gpus.PROVIDERS, "kaggle", lambda: kaggle)
    monkeypatch.setattr(runner_mod.Runner, "colab_wait_s", lambda self, j: 45 * 60.0)
    a, _ = use(colab)
    other = a.file.replace(".mkv", "_b.mkv")
    shutil.copy(a.file, other)
    b = store.create(other, {"full": True, "evaluate": False, "gpu_fallback": ["kaggle"], "duration": 12.0}, None,
                     "colab", runner_mod.clip_id_for(other, {"full": True}))
    store.update(a.id, options={**a.options, "gpu_fallback": ["kaggle"], "duration": 12.0})
    ts = [threading.Thread(target=lambda i=i: runner_mod.Runner(Store(), echo=False).run(i)) for i in (a.id, b.id)]
    for t in ts:
        t.start()
    for t in ts:
        t.join(90)
    ja, jb = store.get(a.id), store.get(b.id)
    assert ja.state == State.DONE and jb.state == State.DONE
    on_kaggle = [j for j in (ja, jb) if j.gpu_provider == "kaggle"]
    assert len(on_kaggle) == 1 and len(kaggle.starts) == 1 and len(colab.starts) == 1  # both ran at the same time
    assert on_kaggle[0].progress["notice"]["message"] == \
        "Colab is busy for about 45 min, so this one runs on Kaggle at the same time."


# ------------------------------------------------------------------ M6c: keep the GPU after a job, warm-up
def test_gpu_settings_default_off_and_validated(setup):  # noqa: F811
    from kodama_engine import server  # noqa: PLC0415

    assert colab_share.settings() == {"keep_after_min": 0, "warmup_on_fix": False, "colab_plan": None}
    g = server._gpu_settings()
    assert g["idle_units_per_10min"] == 0.3  # 1.8 units/h for a T4 (limits.json)
    assert colab_share.save_settings({"keep_after_min": 10})["keep_after_min"] == 10
    for bad in ({"keep_after_min": 5}, {"keep_after_min": True}, {"warmup_on_fix": "yes"}):
        try:
            colab_share.save_settings(bad)
            raise AssertionError(bad)
        except ValueError:
            pass


def test_keep_after_a_job_then_the_next_job_reuses_the_session(setup, monkeypatch):  # noqa: F811
    store, use = setup
    colab_share.save_settings({"keep_after_min": 10})
    colab = FakeColab([["setup", "dubbing", "done"], ["setup", "dubbing", "done"]], slow=0)
    a, r = use(colab)
    r.run(a.id)
    assert store.get(a.id).state == State.DONE and colab.released == 0  # kept, not closed
    assert colab_share.warm_state() == "ready" and colab_share.stale_warm() is None
    b, r = use(colab)
    r.run(b.id)
    assert store.get(b.id).state == State.DONE and colab.reused == [None, f"kodama-{a.id}"]
    assert colab.released == 0 and colab_share.warm_state() == "ready"  # kept again for 10 min
    monkeypatch.setattr(colab_share.time, "time", lambda: time.monotonic() + 1e10)  # 10 min later
    assert colab_share.stale_warm() == f"kodama-{a.id}"  # the engine closes it


def test_a_job_waits_for_a_warm_up_and_takes_its_session(setup, monkeypatch):  # noqa: F811
    from kodama_engine import server  # noqa: PLC0415

    store, use = setup
    monkeypatch.setattr(colab_share, "WAIT_S", 0.05)
    colab = FakeColab([["setup", "dubbing", "done"]], slow=0)
    j, _ = use(colab)
    colab_share.put_warm("kodama-warm", "T4", keep_s=1800, state="warming")
    assert colab_share.warming() and colab_share.take_warm("T4") == (None, None)
    t = threading.Thread(target=lambda: runner_mod.Runner(Store(), echo=False).run(j.id))
    t.start()
    end = time.time() + 60
    while store.get(j.id).state != State.WAITING_GPU and time.time() < end:
        time.sleep(0.05)
    time.sleep(0.5)
    assert colab.starts == []  # it waits for the warm-up instead of opening its own runtime
    assert store.get(j.id).progress["notice"]["message"].startswith("Waiting for Colab: the GPU is being set up")
    colab_share.put_warm("kodama-warm", "T4", keep_s=600)  # the warm-up is done
    t.join(60)
    assert store.get(j.id).state == State.DONE and colab.reused == ["kodama-warm"]

    eng = server.Engine.__new__(server.Engine)
    eng.store = store
    monkeypatch.setattr(server, "_colab_ready", lambda: False)
    assert server.start_warmup(eng) == "unavailable"
    colab_share.put_warm("s", "T4")
    assert server.start_warmup(eng) == "ready"


def test_queue_says_when_each_job_starts_and_is_ready(setup, monkeypatch):  # noqa: F811
    """v1 final: the job setting up the session has place 0 + setup_s; a waiting one wait_s + ready_s (> wait_s)."""
    from kodama_engine import server  # noqa: PLC0415

    store, _ = setup
    now = time.time()
    monkeypatch.setattr(runner_mod.Runner, "gpu_est", lambda self, j: (900.0, 300.0))
    hold = _waiting(store, "/v/a.mkv", now - 300)
    store.update(hold.id, progress={**store.get(hold.id).progress, "colab_claim": now})
    nxt = _waiting(store, "/v/b.mkv", now - 100)
    eng = server.Engine.__new__(server.Engine)
    eng.store = store
    q = server.queue_out(eng, store.get(hold.id))
    assert q == {"provider": "colab", "place": 0, "label": "Setting up the GPU", "setup_s": 300}
    w = server.queue_out(eng, store.get(nxt.id))
    assert w["place"] == 1 and w["wait_s"] is not None and w["ready_s"] > w["wait_s"]
    queued = store.create("/v/d.mkv", {"full": True}, None, "colab", "d_full")
    assert server.queue_out(eng, queued) is None  # not started: no place

"""M6b GPU fixes: a Colab job waits for this app's other Colab run and reuses its session (no fallback to
Kaggle), Kaggle → "Move to Colab", short fallback notices with the details apart, the `waiting` flag."""

from __future__ import annotations

import shutil
import threading
import time

from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from dubpoc.core import colab_share
from dubpoc.core import runner as runner_mod
from dubpoc.core.states import State
from dubpoc.core.store import Store
from dubpoc.providers import gpu as gpus
from dubpoc.providers.gpu import GPUProviderError
from dubpoc.core.events import ErrorInfo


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
        h["session"] = reuse or f"aidub-{job.id}"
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
    assert colab.reused == [None, f"aidub-{a.id}"]  # the same session, set up once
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

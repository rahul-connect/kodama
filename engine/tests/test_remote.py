"""M2: the runner drives an automatic (remote) GPU provider by itself: start, poll, fetch,
import, assemble. A fake remote runs tests/fake_worker.py instead of a real Colab/Kaggle GPU.
Also: re-attach after a disconnect, resume from the saved cache after a lost VM, the Mac-side
rewrite pass for a GPU without keys, and the CLI error mapping."""

from __future__ import annotations

import json
import time
import zipfile
from pathlib import Path

import fake_worker
import pytest
from test_pipeline import make_clip

from kodama_engine.core import runner as runner_mod
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers import remote

HERE = Path(__file__).resolve().parent


class FakeRemote(remote.RemoteGPU):
    label = "Fake remote"
    poll_s = 0.0

    def __init__(self, pid: str, plans: list[list[str]], keys_on_gpu: bool = True, requests: list | None = None):
        self.id, self.plans, self.keys_on_gpu, self.requests = pid, plans, keys_on_gpu, requests
        self.starts, self.released, self.saved = [], 0, 0

    def exe(self) -> str:
        return "fake"

    def status(self) -> dict:
        return {"id": self.id, "status": "ready", "message": ""}

    def start(self, job, job_zip, cache):
        with zipfile.ZipFile(job_zip) as z:
            cands = json.loads(z.read("job/rewrite_candidates.json")) if "job/rewrite_candidates.json" in z.namelist() else None
        n = len(self.starts)
        self.starts.append({"zip": str(job_zip), "cache": str(cache) if cache else None, "candidates": cands})
        return {"provider": self.id, "kernel": f"fake{n}", "started": time.time(), "steps": list(self.plans[n]),
                "zip": str(job_zip), "run": n, "chunk": 0, "chunks": None}

    def poll(self, job, h):
        st = h["steps"].pop(0)
        h["remote_state"], h["new_log"] = st, [f"== remote_state: {st}"]
        if st == "dubbing":
            h["chunk"], h["chunks"] = 1, 2
        return h

    def fetch(self, job, h, dest):
        if h["remote_state"] != "done":
            return None
        out = fake_worker.run(Path(h["zip"]), dest)
        if self.requests and h["run"] == 0:  # the first run of a GPU without keys asks the Mac for rewrites
            with zipfile.ZipFile(out) as z:
                files = {n: z.read(n) for n in z.namelist()}
            rep = json.loads(files["results/report.json"])
            rep["rewrite_requests"] = self.requests
            files["results/report.json"] = json.dumps(rep).encode()
            with zipfile.ZipFile(out, "w") as z:
                for n, b in files.items():
                    z.writestr(n, b)
        return out

    def save_cache(self, job, h, dest):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(b"cache")
        self.saved += 1
        return dest

    def release(self, job, h):
        self.released += 1


@pytest.fixture
def setup(tmp_path, monkeypatch):
    data = tmp_path / "data"
    (data / "input").mkdir(parents=True)
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "appdata"))
    monkeypatch.setenv("KODAMA_DATA_ROOT", str(data))
    monkeypatch.setenv("KODAMA_STEP_RUNNER", str(HERE / "fake_llm_run.py"))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("GROQ_API_KEY", raising=False)
    monkeypatch.setattr(runner_mod, "DATA_ROOT", data)
    video = make_clip(data / "input")
    store = Store()

    def use(prov):
        monkeypatch.setitem(gpus.PROVIDERS, prov.id, lambda: prov)
        j = store.create(str(video), {"full": True, "evaluate": False}, None, prov.id,
                         runner_mod.clip_id_for(str(video), {"full": True}))
        return j, runner_mod.Runner(store, echo=False)

    return store, use


def test_remote_run_end_to_end(setup):
    store, use = setup
    prov = FakeRemote("colab", [["setup", "dubbing", "done"]])
    j, r = use(prov)
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE, j.error
    hist = [h["to_state"] for h in store.history(j.id)]
    assert hist == ["queued", "preparing", "waiting_gpu", "dubbing", "assembling", "evaluating", "done"]
    assert j.progress["remote"]["closed"] and prov.released == 1 and Path(j.output).exists()
    assert prov.saved == 2  # Colab: a progress-cache copy after the finished chunk, and at the end
    events = store.events(j.id, 200)
    assert any(e["type"] == "progress" and "dubbing" in (e.get("message") or "") for e in events)


def test_reattach_after_disconnect(setup):
    store, use = setup
    prov = FakeRemote("kaggle", [["queued", "setup", "dubbing", "dubbing", "done"]])
    j, r = use(prov)
    r.run(j.id)  # (the fake never ends a run by itself unless polled to "done")
    assert store.get(j.id).state == State.DONE and len(prov.starts) == 1


def test_pause_detaches_and_resume_reattaches(setup):
    store, use = setup
    prov = FakeRemote("kaggle", [["setup", "dubbing", "dubbing", "done"]])
    j, r = use(prov)
    orig = prov.poll

    def poll_then_pause(job, h):
        h = orig(job, h)
        if h["remote_state"] == "dubbing" and not h.get("paused_once"):
            h["paused_once"] = True
            store.pause(job.id)  # e.g. `uv run job pause` from another terminal
        return h

    prov.poll = poll_then_pause
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.PAUSED and prov.released == 0  # the remote run goes on
    store.resume(j.id)
    r.run(j.id)
    assert store.get(j.id).state == State.DONE and len(prov.starts) == 1  # same run, re-attached


def test_lost_vm_resumes_from_saved_cache(setup):
    store, use = setup
    prov = FakeRemote("colab", [["setup", "dubbing", "lost"], ["setup", "dubbing", "done"]])
    j, r = use(prov)
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.FAILED and j.error["code"] == "gpu_run_lost" and "goes on from where it stopped" in j.error["action"]
    store.transition(j.id, State.QUEUED, "started again")
    r.run(j.id)
    assert store.get(j.id).state == State.DONE
    assert prov.starts[0]["cache"] is None and prov.starts[1]["cache"].endswith("progress_cache.tgz")


def test_keyless_gpu_gets_rewrites_from_the_mac(setup, monkeypatch):
    store, use = setup
    req = [{"id": 1, "subtitle": "s", "current": "a b c d e f", "problem": "too long", "target_s": 1.0,
            "spoken_now_s": 2.0, "min_words": 1, "max_words": 3, "ideal_words": 3, "previous": "", "next": ""}]
    prov = FakeRemote("kaggle", [["setup", "dubbing", "done"], ["setup", "dubbing", "done"]], keys_on_gpu=False,
                      requests=req)
    from kodama_engine import rewrite_requests

    asked = []
    monkeypatch.setattr(rewrite_requests, "answer",
                        lambda rep, log=print: asked.append(rep["rewrite_requests"]) or
                        [{"id": 1, "from": "a b c d e f", "to": "a b c", "model": "test"}])
    j, r = use(prov)
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE, j.error
    assert asked == [req] and len(prov.starts) == 2
    assert prov.starts[0]["candidates"] is None
    assert prov.starts[1]["candidates"] == [{"id": 1, "from": "a b c d e f", "to": "a b c", "model": "test"}]
    assert prov.starts[1]["cache"]  # the second pass resumes the first one's cache: only rewritten lines regenerate
    assert (Path(j.progress["results_zip"]).parent / "run2").is_dir()  # the second pass made the imported results


def test_error_mapping():
    c, k = remote.ColabGPU(), remote.KaggleGPU()
    assert c.err("To authorize colab-cli, visit this URL", "x").code == "gpu_auth_expired"
    assert c.err("Error: 503 Service Unavailable", "x").code == "gpu_unavailable"
    assert "another Colab runtime" in c.err("Allocation refused (precondition failed). too many active sessions", "x").message
    assert c.err("You have run out of compute units", "x").code == "gpu_quota_exhausted"
    assert k.err("401 - Unauthorized", "x").code == "gpu_auth_expired"
    assert k.err("Maximum weekly GPU quota of 30 hours exceeded", "x").code == "gpu_quota_exhausted"
    assert k.err("something odd", "pushing").code == "gpu_remote_failed"


def test_progress_from_log():
    h = {}
    remote.progress_from_log(remote.clean_log(
        "== remote_state: dubbing\n[job] 8 chunk(s); 3 already finished, continuing at 05:00\n"
        "50%|##   \r100%|####\n[chunk] 5/8: 06:00-08:00, 40 lines to dub\n"), h)
    assert h == {"remote_state": "dubbing", "chunks": 8, "chunk": 4}
    assert remote.clean_log("a\rb\n\n c") == ["b", " c"]


def test_attach_and_collect(setup, monkeypatch, tmp_path):
    """A run started elsewhere (e.g. a Kaggle notebook pushed by hand) is linked to a waiting
    job; `collect` checks it once without waiting and imports it when it has finished."""
    store, use = setup
    monkeypatch.setenv("DRIVE_DIR", str(tmp_path / "drive"))
    prov = FakeRemote("kaggle", [])
    j, r = use(prov)
    store.update(j.id, gpu_provider="manual")
    r.run(j.id)  # prepare + manual export: waiting for a GPU
    assert store.get(j.id).state == State.WAITING_GPU
    j = r.attach(j.id, "kaggle", "someone/kodama-run")
    assert j.gpu_provider == "kaggle" and j.progress["remote"]["kernel"] == "someone/kodama-run"
    zp = runner_mod.DATA_ROOT / "output" / f"{j.clip_id}_job.zip"
    store.update(j.id, progress={**j.progress, "remote": {**j.progress["remote"], "steps": ["queued", "done"],
                                                          "zip": str(zp), "run": 1}})
    j, msg = r.collect(j.id)
    assert "still running" in msg and j.state == State.WAITING_GPU
    j, msg = r.collect(j.id)
    assert msg == "finished" and j.state == State.DONE and Path(j.output).exists()
    assert r.collect(j.id)[1].startswith("no remote run")


def test_step_output_after_non_ascii_log(setup):
    """A remote log with progress bars (non-ASCII) before a step must not hide the step's output."""
    store, use = setup
    prov = FakeRemote("colab", [["setup", "dubbing", "done"]])
    orig = prov.poll

    def noisy(job, h):
        h = orig(job, h)
        h["new_log"] = h["new_log"] + ["100%|██████████| 20/20 ✓ ünïcödé"] * 50
        return h

    prov.poll = noisy
    j, r = use(prov)
    r.run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE and j.output and Path(j.output).exists()


def test_colab_units_measured_from_balance(setup, monkeypatch):
    """Colab's own balance before/after a run is what counts; units/hour is only the fallback."""
    from kodama_engine.core.usage import Meter

    store, use = setup
    prov = FakeRemote("colab", [["setup", "dubbing", "done"], ["setup", "dubbing", "done"]])
    balances = [100.0, 99.4]
    prov.balance = lambda: {"units": balances.pop(0), "rate": 1.3} if balances else None
    orig = prov.start
    prov.start = lambda job, z, c: {**orig(job, z, c), "units_before": (b := prov.balance()) and b["units"]}
    j, r = use(prov)
    r.run(j.id)
    m = Meter()
    assert store.get(j.id).state == State.DONE
    assert m.gpu_used("colab") == pytest.approx(0.6)  # measured, no estimate on top
    assert store.get(j.id).progress["remote"]["units_used"] == pytest.approx(0.6)
    # no balance afterwards: the estimate (units/hour from limits.json) is used instead
    j2, r2 = use(prov)
    r2.run(j2.id)
    assert store.get(j2.id).progress["remote"]["units_measured"] is False

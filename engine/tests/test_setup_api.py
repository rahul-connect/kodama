"""M4b endpoints: remove job, thumbnail, job.eta, storage usage + cleanup, provider test, Colab
sign-in (fake CLI), GPU fallback."""

from __future__ import annotations

import os
import stat
from pathlib import Path

from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import server
from kodama_engine.core import progress, storage
from kodama_engine.core import setup as provsetup
from kodama_engine.core.events import ErrorInfo
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.providers import gpu as gpus


def test_remove_job_thumbnail_and_eta(api):  # noqa: F811
    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "manual"}})
            j = (await r.json())["jobs"][0]
            assert j["eta"] == {"percent": 0, "eta_s": None, "stage": "queued"}
            r = await c.get(f"/v1/jobs/{j['id']}/thumbnail", headers=H)
            assert r.status == 200 and r.headers["Content-Type"] == "image/jpeg"
            assert (await r.read())[:2] == b"\xff\xd8"
            r = await c.delete(f"/v1/jobs/{j['id']}", headers=H)
            assert r.status == 200
            r = await c.get(f"/v1/jobs/{j['id']}", headers=H)
            assert r.status == 404
            assert not (storage.thumbs_dir() / f"{j['id']}.jpg").exists()
        finally:
            await c.close()
            eng.shutdown(1)

    run(go())


def test_eta_moves_through_the_stages():
    class J:
        def __init__(self, state, progress=None, resume=None, provider="colab"):
            self.state, self.progress, self.resume_state, self.gpu_provider = state, progress or {}, resume, provider
            self.options = {"duration": 80.0, "evaluate": True}

    t0 = 1000.0
    hist = [{"from_state": "queued", "to_state": "preparing", "ts": t0},
            {"from_state": "preparing", "to_state": "waiting_gpu", "ts": t0 + 50},
            {"from_state": "waiting_gpu", "to_state": "dubbing", "ts": t0 + 500}]
    a = progress.overall(J(State.PREPARING), hist[:1], 780, 450, now=t0 + 10)
    b = progress.overall(J(State.WAITING_GPU), hist[:2], 780, 450, now=t0 + 300)
    c = progress.overall(J(State.DUBBING, {"remote": {"chunk": 1, "chunks": 2}}), hist, 780, 450, now=t0 + 520)
    assert 0 < a["percent"] < b["percent"] < c["percent"] < 100
    assert a["eta_s"] > b["eta_s"] > c["eta_s"] > 0
    assert progress.overall(J(State.PAUSED, resume=State.DUBBING), hist, 780, 450, now=t0 + 600)["eta_s"] is None
    assert progress.overall(J(State.WAITING_GPU, provider="manual"), hist[:2], now=t0 + 60)["eta_s"] is None
    assert progress.overall(J(State.DONE), hist)["percent"] == 100


def test_storage_usage_and_cleanup_keep_unfinished_work(setup):  # noqa: F811
    store, use = setup
    data = Path(os.environ["KODAMA_DATA_ROOT"])
    done = store.create("/v/a.mkv", {"full": True}, None, "manual", "a_full")
    store.transition(done.id, State.FAILED, "x")
    store.transition(done.id, State.QUEUED, "x")
    live = store.create("/v/b.mkv", {"full": True}, None, "colab", "b_full")
    for jid in (done.id, live.id):
        (data / "output" / "remote" / jid).mkdir(parents=True)
        (data / "output" / "remote" / jid / "r.zip").write_bytes(b"x" * 1000)
    store.delete(done.id)  # removed from the list: its downloads are cleanable now
    (data / "output" / "a_full_job.zip").write_bytes(b"x" * 500)
    (data / "output" / "b_full_job.zip").write_bytes(b"x" * 500)
    (data / "output" / "mine_dubbed.mkv").write_bytes(b"x" * 300)
    u = {i["id"]: i for i in storage.usage(store, data)["items"]}
    assert u["gpu_downloads"]["bytes"] == 1000 and u["job_packages"]["bytes"] == 500
    assert u["dubbed_videos"]["bytes"] == 300 and not u["dubbed_videos"]["can_clean"]
    out = storage.cleanup(store, ["gpu_downloads", "job_packages"], data)
    assert out["freed_bytes"] == 1500
    assert (data / "output" / "remote" / live.id / "r.zip").exists()  # unfinished job: kept
    assert (data / "output" / "b_full_job.zip").exists()
    assert not (data / "output" / "a_full_job.zip").exists()
    assert (data / "output" / "mine_dubbed.mkv").exists()


def test_provider_tests_without_accounts(monkeypatch, home):
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.setattr(provsetup, "env_value", lambda name: None)
    assert provsetup.test("manual")["ok"]
    g = provsetup.test("gemini")
    assert not g["ok"] and g["code"] == "key_missing" and g["action"]
    c = provsetup.test("colab")  # KODAMA_NO_REMOTE_TOOLS: the CLI counts as missing
    assert not c["ok"] and c["code"] == "colab_cli_missing"
    assert provsetup.test("local_nvidia")["code"] == "gpu_unavailable"  # This computer (old id): not set up
    calls = []
    monkeypatch.setattr(provsetup, "env_value", lambda name: "k-123")
    monkeypatch.setattr(provsetup, "_http", lambda url, headers, timeout=15: (calls.append(url), (401, "API key not valid"))[1])
    g = provsetup.test("gemini")
    assert g["code"] == "key_rejected" and "k-123" not in str(g) and calls


def test_colab_signin_with_a_fake_cli(tmp_path, monkeypatch, home):
    fake = tmp_path / "colab"
    fake.write_text("#!/bin/sh\n"
                    "if [ -f \"$0.ok\" ]; then echo 'no sessions'; exit 0; fi\n"
                    "echo 'Please visit this URL to authorize this application: https://accounts.google.com/o/oauth2/auth?x=1'\n"
                    "printf 'Enter the authorization code: '\n"
                    "read code\n"
                    "if [ \"$code\" = good ]; then touch \"$0.ok\"; exit 0; fi\n"
                    "echo 'invalid_grant'; exit 1\n")
    fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
    from kodama_engine.providers import remote

    monkeypatch.setattr(remote.ColabGPU, "exe", lambda self: str(fake))
    s = provsetup.ColabSignIn()
    r = s.begin()
    assert r == {"state": "needs_code", "url": "https://accounts.google.com/o/oauth2/auth?x=1"}
    assert s.finish("bad")["state"] == "failed"
    assert s.begin()["state"] == "needs_code"
    assert s.finish("good")["state"] == "signed_in"
    assert s.begin()["state"] == "signed_in"  # already signed in: no new flow


def test_gpu_fallback_to_the_next_provider(setup):  # noqa: F811
    store, use = setup

    class NoQuota(FakeRemote):
        def check(self):
            raise gpus.GPUProviderError(ErrorInfo("gpu_quota_exhausted", "No units left.", "Wait."))

    j, r = use(NoQuota("colab", [["done"]]))
    ok = FakeRemote("kaggle", [["setup", "dubbing", "done"]])
    from _pytest.monkeypatch import MonkeyPatch

    mp = MonkeyPatch()
    mp.setitem(gpus.PROVIDERS, "kaggle", lambda: ok)
    try:
        store.update(j.id, options={**j.options, "gpu_fallback": ["kaggle"]})
        events = []
        unsub = store.bus.subscribe(events.append)
        r.run(j.id)
        unsub()
        j = store.get(j.id)
        assert j.gpu_provider == "kaggle" and j.state == State.DONE, (j.state, j.error)
        assert any(e.type == "warning" and e.data.get("code") == "gpu_fallback" for e in events)
    finally:
        mp.undo()




def test_colab_account_and_sign_out_with_a_fake_python(tmp_path, monkeypatch):
    """Settings → Colab: who is signed in (the CLI's own Python prints only the email), and sign out."""
    from kodama_engine.core import colab_account

    state = tmp_path / "signed_in"
    state.write_text("1")
    fake = tmp_path / "python"
    fake.write_text("#!/bin/sh\n"
                    f"case \"$2\" in *delete_password*) rm -f {state}; echo '{{\"signed_in\": false}}'; exit 0;; esac\n"
                    f"if [ -f {state} ]; then echo '{{\"signed_in\": true, \"account\": \"me@example.com\"}}';"
                    " else echo '{\"signed_in\": false}'; fi\n")
    fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
    monkeypatch.setenv("KODAMA_COLAB_PYTHON", str(fake))
    monkeypatch.setattr(colab_account, "LEGACY", tmp_path / "token.json")
    colab_account.forget()
    assert colab_account.account() == {"signed_in": True, "account": "me@example.com"}
    assert colab_account.sign_out() == {"signed_in": False, "account": None}
    assert colab_account.account() == {"signed_in": False, "account": None}
    colab_account.forget()

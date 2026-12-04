"""M7a: errors in plain words for the app (no paths, ids or commands), the common failures, low disk, the job log."""

from __future__ import annotations

import asyncio
from collections import namedtuple

from test_api import H, TOKEN, api, client  # noqa: F401  (fixture)
from test_remote import setup  # noqa: F401  (fixture)

from dubpoc import server
from dubpoc.core import runner as runner_mod
from dubpoc.core.appdata import logs_dir
from dubpoc.core.events import ErrorInfo, plain, public_error
from dubpoc.core.runner import KNOWN
from dubpoc.core.store import Store


def test_plain_removes_paths_ids_and_commands():
    assert plain("See /Users/me/Library/Application Support/Kodama/logs/j_1a2b3c.log, fix the cause, "
                 "then `uv run job start j_1a2b3c`.") == "Show log has the details, fix the cause, then Try again."
    assert plain("Unexpected error. See /Users/me/Library/Application Support/Kodama/logs/engine.log.") == \
        "Unexpected error. Show log has the details."
    assert plain("job j_88abe4: cannot go from queued to queued") == "this job: cannot go from queued to queued"
    assert plain("assemble stopped: Video not found: /Users/me/Movies/Ippo 01.mkv") == \
        "assemble stopped: Video not found: Ippo 01.mkv"
    assert plain("`uv run job resume j_000aaa` re-attaches") == "Resume re-attaches"
    assert plain("Colab: the run was lost (no reply).") == "Colab: the run was lost (no reply)."  # nothing to change


def test_common_failures_in_the_apps_words():
    e = public_error({"code": "gpu_quota_exhausted", "message": "Colab says your compute units are used up.",
                      "action": "start the job with `--gpu kaggle`."})
    assert e["message"] == "Your Colab compute units are used up." and "Try again" in e["action"]
    assert "Kaggle" in public_error({"code": "gpu_quota_exhausted", "message": "Your weekly Kaggle GPU hours are used up.",
                                     "action": ""})["message"]
    e = public_error({"code": "gpu_auth_expired", "message": "The Colab login has expired.", "action": "Run `colab sessions`"})
    assert e["message"] == "You are signed out of Colab." and "colab sessions" not in e["action"]
    assert ".env" not in public_error({"code": "gpu_auth_expired", "message": "Kaggle refused the API token.",
                                       "action": "put it in .env"})["action"]
    assert public_error({"code": "no_internet", "message": "x", "action": "y"})["message"] == "There is no internet connection."
    assert "used up" in public_error({"code": "llm_quota", "message": "x", "action": "y"})["message"]
    assert public_error({"code": "disk_low", "message": "Only 1.2 GB is free.", "action": "x"})["action"].startswith("Free some space")

    def code(out: str) -> str:
        import re
        return next(c for pat, c, _m, _a in KNOWN if re.search(pat, out))

    assert code("httpx.ConnectError: [Errno 8] nodename nor servname provided, or not known") == "no_internet"
    assert code("OSError: [Errno 28] No space left on device") == "disk_full"
    assert code("RuntimeError: names: no provider answered (ClientError: 429 RESOURCE_EXHAUSTED)") == "llm_quota"
    assert code("RuntimeError: names: no provider answered (ServerError: 503 UNAVAILABLE)") == "llm_unavailable"


def test_a_job_fails_before_any_work_when_the_disk_is_almost_full(home, tmp_path, monkeypatch):
    st = Store()
    j = st.create(str(tmp_path / "v.mkv"), {"full": True}, str(tmp_path), "colab", "v_full")
    Usage = namedtuple("Usage", "total used free")
    monkeypatch.setattr(runner_mod.shutil, "disk_usage", lambda p: Usage(500e9, 499e9, 1.2e9))
    err = runner_mod.low_disk(j)
    assert err.code == "disk_low" and "1.2 GB" in err.message
    monkeypatch.setattr(runner_mod.shutil, "disk_usage", lambda p: Usage(500e9, 100e9, 400e9))
    assert runner_mod.low_disk(j) is None


def test_errors_and_the_job_log_over_the_api(api):  # noqa: F811
    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            jid = (await (await c.post("/v1/jobs", headers=H, json={"files": [api["video"]],
                                       "options": {"gpu": "colab"}})).json())["jobs"][0]["id"]
            assert await (await c.get(f"/v1/jobs/{jid}/log", headers=H)).json() == {"text": "", "truncated": False}
            (logs_dir() / f"{jid}.log").write_text("== prepare\nstep output\n")
            assert (await (await c.get(f"/v1/jobs/{jid}/log", headers=H)).json())["text"].endswith("step output\n")
            eng.store.transition(jid, runner_mod.State.FAILED, "x", error=ErrorInfo(
                "prepare_failed", f"prepare stopped: /Users/me/{jid}/clip.wav missing",
                f"See {logs_dir() / (jid + '.log')}, fix the cause, then `uv run job start {jid}`."))
            j = await (await c.get(f"/v1/jobs/{jid}", headers=H)).json()
            assert j["error"]["message"] == "prepare stopped: clip.wav missing"
            assert j["error"]["action"] == "Show log has the details, fix the cause, then Try again."
            assert eng.store.get(jid).error["action"].startswith("See /")  # the CLI keeps the full text
            ev = await (await c.get(f"/v1/jobs/{jid}/events", headers=H)).json()
            assert all("/Users" not in str(e.get("error")) for e in ev["events"])
        finally:
            await c.close()
            eng.shutdown(5)

    asyncio.run(go())


def test_the_old_app_data_folder_moves_to_kodama(tmp_path):
    from dubpoc.core import appdata
    old = tmp_path / "AIDubStudio"
    (old / "voices" / "hajime-no-ippo").mkdir(parents=True)
    (old / "jobs.db").write_bytes(b"db")
    appdata.migrate(tmp_path)
    new = tmp_path / "Kodama"
    assert (new / "jobs.db").read_bytes() == b"db" and (new / "voices" / "hajime-no-ippo").is_dir()
    assert old.is_symlink() and (old / "jobs.db").read_bytes() == b"db"  # old paths still work
    appdata.migrate(tmp_path)  # once only
    assert (new / "jobs.db").exists()

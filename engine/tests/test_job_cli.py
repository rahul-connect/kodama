"""M1 end to end through `job` (the CLI over the job store): create -> start (prepare with the
offline LLM, manual GPU export) -> fake worker -> import-results (assemble) -> done.
Pause/cancel/stub providers on the way. No GPU, no network for the LLM."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import fake_worker
import pytest
from test_pipeline import make_clip

HERE = Path(__file__).resolve().parent


@pytest.fixture
def env(tmp_path):
    data = tmp_path / "data"
    (data / "input").mkdir(parents=True)
    e = {k: v for k, v in os.environ.items() if k not in ("GEMINI_API_KEY", "GROQ_API_KEY")}
    e.update(KODAMA_DATA_ROOT=str(data), KODAMA_HOME=str(tmp_path / "appdata"), DRIVE_DIR=str(tmp_path / "drive"),
             KODAMA_STEP_RUNNER=str(HERE / "fake_llm_run.py"))
    return {"data": data, "env": e, "tmp": tmp_path}


def job(env, *args, ok=True):
    r = subprocess.run([sys.executable, "-m", "kodama_engine.jobcli", *args], cwd=env["data"], env=env["env"],
                       capture_output=True, text=True)
    assert (r.returncode == 0) == ok, r.stdout[-3000:] + r.stderr[-3000:]
    return r.stdout + r.stderr


def status(env, jid):
    return json.loads(job(env, "status", jid, "--json"))


def test_job_lifecycle(env):
    video = make_clip(env["data"] / "input")
    out = env["tmp"] / "Dubbed"
    job(env, "create", str(video), "--no-evaluate", "--output-dir", str(out))
    jid = json.loads(job(env, "list", "--json"))["jobs"][0]["id"]
    assert status(env, jid)["state"] == "queued"

    # a GPU provider that cannot run here fails clearly, before any work (This computer: no voice tools)
    job(env, "start", jid, "--gpu", "local")
    s = status(env, jid)
    assert s["state"] == "failed" and s["error"]["code"] == "gpu_unavailable"
    # so does an automatic one whose command-line tool is not installed
    job(env, "start", jid, "--gpu", "colab")
    s = status(env, jid)
    assert s["state"] == "failed" and s["error"]["code"] == "colab_cli_missing"
    assert "uv tool install google-colab-cli" in s["error"]["action"] and "history" in s

    # manual: prepare, then the job zip is exported and the job waits for the GPU
    o = job(env, "start", jid, "--gpu", "manual")
    assert "import-results" in o
    s = status(env, jid)
    assert s["state"] == "waiting_gpu" and s["clip_id"] == "Test_Show_sample_full"
    assert (env["tmp"] / "drive" / "Test_Show_sample_full_job.zip").exists()

    est = json.loads(job(env, "estimate", jid, "--json"))
    assert est["prepared"] and est["dubbed_lines"] == 3

    # pause / resume keep the state
    job(env, "pause", jid)
    assert status(env, jid)["state"] == "paused"
    job(env, "resume", jid)
    assert status(env, jid)["state"] == "waiting_gpu"

    # wrong zip is refused with a plain error, the job is unchanged
    o = job(env, "import-results", jid, str(env["data"] / "output" / "Test_Show_sample_full_job.zip"), ok=False)
    assert "not a results zip" in o and status(env, jid)["state"] == "waiting_gpu"

    res = fake_worker.run(env["data"] / "output" / "Test_Show_sample_full_job.zip", env["tmp"] / "colab")
    job(env, "import-results", jid, str(res))
    s = status(env, jid)
    assert s["state"] == "done", s
    assert s["output"] == str(out / "Test_Show_sample [EN dub].mkv") and Path(s["output"]).exists()
    assert [h["to_state"] for h in s["history"]] == [
        "queued", "failed", "queued", "failed", "queued", "preparing", "waiting_gpu", "paused", "waiting_gpu",
        "dubbing", "assembling", "evaluating", "done"]
    usage = json.loads(job(env, "usage", "--json"))
    assert usage["gpu"]["manual"]["week_h"] == 0.1  # the fake report's 6-minute session
    assert any(p["requests_today"] for p in usage["llm_today"]) is False  # fake LLM: nothing real was asked

    # done is final
    job(env, "pause", jid, ok=False)

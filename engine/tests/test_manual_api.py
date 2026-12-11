"""M8b: Manual GPU from the app (docs/API.md "Manual GPU"): the job zip's place, a fresh notebook of this engine on
every call, bringing back the results zip the notebook saved."""

from __future__ import annotations

import json
import zipfile
from pathlib import Path

import fake_worker
from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import setup  # noqa: F401  (fixture)

from kodama_engine import server
from kodama_engine.core.appdata import app_dir
from kodama_engine.paths import COLAB_DIR


def test_the_notebook_is_always_this_engines_own(tmp_path):
    d = tmp_path / "nb"
    d.mkdir()
    (d / "Kodama GPU worker 0.9.0.ipynb").write_text("an old copy")  # never handed out again
    out = server.fresh_notebook(d)
    nb = Path(out["notebook"])
    assert [p.name for p in d.glob("*.ipynb")] == [nb.name]
    assert nb.read_bytes() == (COLAB_DIR / server.NOTEBOOK).read_bytes()
    assert out["version"] in nb.name and out["colab_url"].startswith("https://colab.research.google.com/")
    nb.write_text("edited by hand")
    assert Path(server.fresh_notebook(d)["notebook"]).read_bytes() == (COLAB_DIR / server.NOTEBOOK).read_bytes()


def test_the_notebook_uses_the_files_the_job_zip_ships():
    """Every /content/job/<file> the notebook runs is in the job zip (prepare copies COLAB_DIR), and nothing in it
    still uses a name from before the rename."""
    import re

    from kodama_engine import prepare

    src = (COLAB_DIR / server.NOTEBOOK).read_text()
    used = set(re.findall(r"/content/job/([\w.]+)", src))
    assert {"setup_runtime.sh", "colab_worker.py", "pack_results.py"} <= used
    shipped = set(re.findall(r'"([\w]+\.(?:py|sh))"', Path(prepare.__file__).read_text()))  # what prepare copies
    assert used <= shipped, used - shipped
    for f in used:
        assert (COLAB_DIR / f).exists()
    nb = json.loads(src)
    assert nb["nbformat"] == 4 and nb["metadata"]["accelerator"] == "GPU"
    for old in ("dubpoc", "DUBPOC"):
        assert old not in src
        for f in used:
            assert old not in (COLAB_DIR / f).read_text()


def test_a_manual_job_from_the_app(api, tmp_path, monkeypatch):  # noqa: F811
    monkeypatch.setenv("DRIVE_DIR", str(tmp_path / "drive"))  # never the user's real Google Drive
    from kodama_engine.providers import gpu as gpus

    monkeypatch.setattr(gpus, "DATA_ROOT", api["data"])

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]],
                                                          "options": {"gpu": "manual", "evaluate": False}})
            jid = (await r.json())["jobs"][0]["id"]
            assert (await r.json())["jobs"][0]["manual"] is None  # queued: nothing to run yet
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            j = await wait_state(c, jid, {"waiting_gpu", "failed"})
            assert j["state"] == "waiting_gpu", j["error"]
            m = j["manual"]
            job_zip = Path(m["job_zip"])
            assert m["exists"] and job_zip.is_file() and m["in_drive"] is True
            assert (tmp_path / "drive" / job_zip.name).is_file()
            with zipfile.ZipFile(job_zip) as z:  # what the notebook runs is in the zip it is given
                names = set(z.namelist())
            assert {"job/setup_runtime.sh", "job/colab_worker.py", "job/pack_results.py"} <= names

            nb = await (await c.post("/v1/notebook", headers=H)).json()
            assert Path(nb["notebook"]).parent == app_dir() / "notebook" and Path(nb["notebook"]).is_file()

            r = await c.post(f"/v1/jobs/{jid}/results", headers=H, json={"file": str(tmp_path / "nope.zip")})
            assert r.status == 400 and (await r.json())["error"]["code"] == "bad_request"
            r = await c.post(f"/v1/jobs/{jid}/results", headers=H, json={"file": str(job_zip)})  # the wrong zip
            e = (await r.json())["error"]
            assert r.status == 400 and e["code"] == "results_invalid" and "job zip" in e["action"]
            other = tmp_path / "other_results.zip"
            with zipfile.ZipFile(other, "w") as z:
                z.writestr("results/report.json", json.dumps({"clip_id": "Someone_else_full", "chunks": [{}]}))
            r = await c.post(f"/v1/jobs/{jid}/results", headers=H, json={"file": str(other)})
            assert r.status == 400 and (await r.json())["error"]["code"] == "results_wrong_job"

            results = fake_worker.run(job_zip, tmp_path / "colab")
            r = await c.post(f"/v1/jobs/{jid}/results", headers=H, json={"file": str(results)})
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            assert j["manual"] is None and Path(j["output"]).is_file()
            r = await c.post(f"/v1/jobs/{jid}/results", headers=H, json={"file": str(results)})
            assert r.status == 409
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())

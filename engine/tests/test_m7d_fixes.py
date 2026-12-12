"""M7d fixes: file names with spaces, brackets, quotes and unicode end in a delivered file; a job is done only with
its file; a finished job without its file is delivered from what assemble wrote; the old output folder moves;
"Locate file…"."""

from __future__ import annotations

from pathlib import Path

from test_api import H, TOKEN, client, run  # noqa: F401
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import server
from kodama_engine.core import runner as runner_mod
from kodama_engine.core import service
from kodama_engine.core.states import State

ODD = "[Kitefox] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6] 'quoted' \"q\" 日本語"


def test_wrote_reads_paths_with_any_character():
    out = (f"…\nWrote output/{ODD}_0301_job.zip (7.1 MB): 30 lines to dub, 2 kept original.\n"
           f"Wrote output/{ODD}_0301_dubbed.mkv  (dub subtitles: 30 spoken + 2 original)\n")
    assert runner_mod.wrote(out, "_job.zip") == f"output/{ODD}_0301_job.zip"
    assert runner_mod.wrote(out, ".mkv") == f"output/{ODD}_0301_dubbed.mkv"
    assert runner_mod.wrote("Wrote output/a b_subtitled.mkv  (subtitles only)", "_subtitled.mkv") == "output/a b_subtitled.mkv"
    assert runner_mod.wrote("nothing here", ".mkv") is None


def odd_job(setup, tmp_path):  # noqa: F811
    store, use = setup
    data = runner_mod.DATA_ROOT
    src = next((data / "input").glob("*.mkv"))
    video = src.rename(src.with_name(f"{ODD}.mkv"))
    out_dir = tmp_path / "Movies" / "Kodama"  # does not exist yet
    prov = FakeRemote("colab", [["setup", "dubbing", "done"]])
    use(prov)  # registers the fake provider
    j = store.create(str(video), {"full": True, "evaluate": False}, str(out_dir), "colab",
                     runner_mod.clip_id_for(str(video), {"full": True}))
    return store, j, out_dir


def test_odd_file_name_is_dubbed_and_delivered_into_a_new_folder(setup, tmp_path):  # noqa: F811
    store, j, out_dir = odd_job(setup, tmp_path)
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE, j.error
    assert j.clip_id and j.clip_id.startswith(ODD)
    assert Path(j.output) == out_dir / f"{ODD} [EN dub].mkv" and Path(j.output).is_file()


def test_done_only_with_the_file(setup, tmp_path, monkeypatch):  # noqa: F811
    store, j, _ = odd_job(setup, tmp_path)
    real = runner_mod.Runner.made

    def lost(self, job, rel, step):  # assemble "wrote" a path that is not there
        return real(self, job, "output/missing_dubbed.mkv" if step == "assemble" else rel, step)

    monkeypatch.setattr(runner_mod.Runner, "made", lost)
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    assert j.state == State.FAILED and j.error["code"] == "output_missing" and "Try again" in j.error["action"]
    # Try again re-assembles from the GPU results (no new GPU run)
    monkeypatch.setattr(runner_mod.Runner, "made", real)
    assert service.ready_to_start(store, j).state == State.ASSEMBLING
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    assert j.state == State.DONE and Path(j.output).is_file()


def test_a_finished_job_without_its_file_is_delivered(setup, tmp_path):  # noqa: F811
    store, j, out_dir = odd_job(setup, tmp_path)
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    Path(j.output).unlink()
    store.update(j.id, output=None)  # what the space-in-the-name bug left behind
    eng = server.Engine(token=TOKEN)
    eng.store = store
    assert eng.heal_outputs() == [j.id]
    j = store.get(j.id)
    assert Path(j.output) == out_dir / f"{ODD} [EN dub].mkv" and Path(j.output).is_file()
    assert eng.heal_outputs() == []  # nothing to do the second time


def test_missing_file_and_locate(setup, tmp_path):  # noqa: F811
    store, j, out_dir = odd_job(setup, tmp_path)
    runner_mod.Runner(store, echo=False).run(j.id)
    j = store.get(j.id)
    j2 = store.create(str(tmp_path / "ep1.mkv"), {}, str(out_dir), "colab", "ep1_full")

    async def go():
        eng = server.Engine(token=TOKEN)
        eng.store = store
        c = await client(eng)
        try:
            d = await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json()
            assert d["output_exists"] is True
            moved = Path(j.output).with_name("moved.mkv")
            Path(j.output).rename(moved)
            d = await (await c.get(f"/v1/jobs/{j.id}", headers=H)).json()
            assert d["output_exists"] is False
            r = await c.post(f"/v1/jobs/{j.id}/output", headers=H, json={"file": str(tmp_path / "nope.mkv")})
            assert r.status == 400
            d = await (await c.post(f"/v1/jobs/{j.id}/output", headers=H, json={"file": str(moved)})).json()
            assert d["output"] == str(moved) and d["output_exists"] is True
            assert (await (await c.get(f"/v1/jobs/{j2.id}", headers=H)).json())["output_exists"] is None  # queued
        finally:
            await c.close()

    run(go())


def test_never_globs_a_user_file_name(tmp_path, monkeypatch):
    from kodama_engine import prepare  # noqa: PLC0415

    clips = tmp_path / "clips"
    (clips / "[Kitefox] Show [AB]_0100" / "job").mkdir(parents=True)
    other = clips / "T Show A_0100"  # a glob of "[Kitefox] Show [AB]_*" matches this one
    (other / "job").mkdir(parents=True)
    (other / "job" / "lines.json").write_text("not json")
    (other / "overrides.json").write_text("{}")
    monkeypatch.setattr(prepare, "WORK", tmp_path)
    prepare.use_clip_overrides([], "[Kitefox] Show [AB]", "other")  # would fail reading the other clip

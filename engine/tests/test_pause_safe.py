"""Pause never fails a job, every wait's words end with the wait, low disk does not flip back and forth, a stopped
re-dub of fixes keeps the finished dub, and Try again continues from the last finished step (fakes only)."""
from __future__ import annotations

import json
from pathlib import Path

import pytest

from kodama_engine import server
from kodama_engine.core import lifecycle, service
from kodama_engine.core.events import ErrorInfo, public_error
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from test_m8c import TOKEN, eng, working_job  # noqa: F401  (fixture)

S = State


def test_pausing_twice_is_nothing_not_an_error(eng, tmp_path):  # noqa: F811
    j = working_job(eng.store, tmp_path)
    eng.store.pause(j.id)
    n = len(eng.store.history(j.id))
    again = eng.store.transition(j.id, S.PAUSED, "engine stopped", owner_pid=None)  # the old crash: paused -> paused
    assert again.state == S.PAUSED and again.resume_state == S.PREPARING  # still resumes into the step it was in
    assert len(eng.store.history(j.id)) == n  # no history row, no state event
    eng.store.pause(j.id)
    assert eng.store.get(j.id).state == S.PAUSED and eng.store.resume(j.id).state == S.PREPARING


def test_a_bug_while_paused_or_stopping_never_fails_the_job(eng, tmp_path, monkeypatch):  # noqa: F811
    eng.run_job = server.Engine.run_job.__get__(eng)
    j = working_job(eng.store, tmp_path)

    def boom(self, jid):
        Store().pause(jid)  # paused meanwhile, then something unexpected breaks
        raise RuntimeError("socket closed")

    monkeypatch.setattr(server.Runner, "run", boom)
    eng.run_job(j.id)
    eng.threads[j.id].join(10)
    assert eng.store.get(j.id).state == S.PAUSED and eng.store.get(j.id).error is None
    # the engine stopping (quit, restart) while a step runs: paused with Resume, never failed
    eng.store.resume(j.id)
    monkeypatch.setattr(server.Runner, "run", lambda self, jid: (_ for _ in ()).throw(RuntimeError("x")))
    eng.stop.set()
    eng.run_job(j.id)
    eng.threads[j.id].join(10)
    assert eng.store.get(j.id).state == S.PAUSED


def test_an_unexpected_error_is_plain_words_with_the_details_behind(eng, tmp_path, monkeypatch):  # noqa: F811
    eng.run_job = server.Engine.run_job.__get__(eng)
    j = working_job(eng.store, tmp_path)
    monkeypatch.setattr(server.Runner, "run", lambda self, jid: (_ for _ in ()).throw(KeyError("speaker")))
    eng.run_job(j.id)
    eng.threads[j.id].join(10)
    j2 = eng.store.get(j.id)
    assert j2.state == S.FAILED
    pub = public_error(j2.error)
    assert pub["message"] == "Something went wrong in the engine." and "KeyError" in pub["details"]
    old = public_error({"code": "internal_error", "message": "The engine hit an unexpected error: InvalidTransition: "
                        "job j_b110f0: paused -> paused", "action": "Start the job again."})
    assert "InvalidTransition" not in old["message"] + old["action"] and "InvalidTransition" in old["details"]
    step = public_error({"code": "prepare_failed", "message": "prepare stopped with an error: ValueError: bad", "action": "x"})
    assert "ValueError" not in step["message"]


def test_warnings_end_with_their_state(eng, tmp_path):  # noqa: F811
    j = working_job(eng.store, tmp_path)
    from kodama_engine.core.runner import Runner

    Runner(eng.store, echo=False).wait_for(j.id, "internet")
    assert eng.store.get(j.id).progress["notice"]["message"].startswith("Waiting for internet")
    eng.store.resume(j.id)  # by the user (Resume) or by itself
    assert not {"notice", "resume_reason"} & set(eng.store.get(j.id).progress)
    eng.store.update(j.id, progress={**eng.store.get(j.id).progress, "llm_choice": {"x": 1},
                                     "resume_reason": "llm_choice", "notice": {"message": "Waiting for your choice"}})
    eng.store.pause(j.id)
    eng.store.cancel(j.id)
    assert not {"notice", "resume_reason", "llm_choice"} & set(eng.store.get(j.id).progress)


def test_low_disk_hovering_at_the_limit_never_flips(eng, tmp_path, monkeypatch):  # noqa: F811
    j = working_job(eng.store, tmp_path)
    free = {"gb": lifecycle.DISK_MIN_GB - 0.1}
    monkeypatch.setattr(lifecycle, "DISK_FREE", lambda p: int(free["gb"] * 1e9))
    assert eng.lifecycle_tick()["paused"] == [j.id]
    flips = []
    for gb in (2.1, 1.9, 2.3, 3.5, 2.0, 3.9):  # around the limit, and up to just under limit + margin
        free["gb"] = gb
        d = eng.lifecycle_tick()
        flips += d["resumed"] + d["paused"]
    assert flips == [] and eng.store.get(j.id).state == S.PAUSED
    free["gb"] = lifecycle.DISK_MIN_GB + lifecycle.DISK_MARGIN_GB
    assert eng.lifecycle_tick()["resumed"] == [j.id]
    free["gb"] = lifecycle.DISK_MIN_GB + 0.5  # running again just above the limit: it keeps going
    assert eng.lifecycle_tick()["paused"] == []


def redub_job(store: Store, tmp_path: Path):
    prev = tmp_path / "v [EN dub].mkv"
    prev.write_bytes(b"x")
    j = working_job(store, tmp_path)
    for s in (S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING, S.DONE):
        store.transition(j.id, s, "test")
    store.update(j.id, output=str(prev))
    store.put_review(j.id, {"fixes": {"9": {"skip": True}}})  # a newer fix saved meanwhile
    store.transition(j.id, S.QUEUED, "re-dub", progress={"fixes": True, "previous_output": str(prev),
                                                        "redub_lines": [4, 5]}, output=None)
    store.put_review(j.id, {"fixes": {"9": {"skip": True}},
                            "running": {"fixes": {"4": {"skip": True}, "5": {"dub_text": "Hi"}}, "names": {},
                                        "line_ids": [4, 5]}})
    store.transition(j.id, S.PREPARING, "test")
    return store.get(j.id), prev


@pytest.mark.parametrize("how", ["failed", "cancelled"])
def test_a_stopped_redub_keeps_the_finished_dub_and_its_fixes_wait(eng, tmp_path, how):  # noqa: F811
    j, prev = redub_job(eng.store, tmp_path)
    if how == "cancelled":
        eng.store.cancel(j.id)
    else:
        eng.store.transition(j.id, S.FAILED, "x", error=ErrorInfo("prepare_failed", "prepare stopped.", "x"))
    eng.next_batch(eng.store, j.id)
    j2 = eng.store.get(j.id)
    assert j2.state == S.DONE and j2.output == str(prev) and j2.error is None
    st = j2.progress["redub_stopped"]
    assert st["fixes"] == 2 and st["line_ids"] == [4, 5] and st["cancelled"] == (how == "cancelled")
    r = eng.store.review(j.id)
    assert set(r["fixes"]) == {"4", "5", "9"} and "running" not in r  # every fix waits again
    out = server._redub_out(eng, j2)
    assert out["redub_stopped"]["fixes"] == 2 and out["fixes_waiting"] == 3 and out["redub_fixes"] is None


def test_resume_of_a_stopped_redub_applies_the_waiting_fixes(eng, tmp_path, monkeypatch):  # noqa: F811
    j, prev = redub_job(eng.store, tmp_path)
    eng.store.cancel(j.id)
    eng.next_batch(eng.store, j.id)
    patched, started = [], []
    monkeypatch.setattr(service, "patch_lines", lambda job, items: patched.extend(i["id"] for i in items))
    monkeypatch.setattr(server, "start_redub_sync", lambda e, st, job, ids, extra: started.append(ids))
    assert eng.apply_saved(eng.store, eng.store.get(j.id), eng.store.get(j.id).progress["redub_stopped"]["line_ids"])
    assert sorted(patched) == [4, 5, 9] and started == [[4, 5, 9]]


def test_pause_and_quit_during_a_redub_leaves_it_paused_then_resume_goes_on(eng, tmp_path):  # noqa: F811
    j, prev = redub_job(eng.store, tmp_path)
    assert eng.pause_all() == [j.id]
    eng.store.transition(j.id, S.PAUSED, "engine stopped", owner_pid=None)  # the step's own stop: no error now
    j2 = eng.store.get(j.id)
    assert j2.state == S.PAUSED and j2.progress["previous_output"] == str(prev)
    assert server._redub_out(eng, j2)["redub_fixes"] == 2  # still "Re-dubbing 2 fixes", Watch & review stays
    assert eng.store.resume(j.id).state == S.PREPARING


def test_resume_after_a_restart(eng, tmp_path, monkeypatch):  # noqa: F811
    j = working_job(eng.store, tmp_path, S.ASSEMBLING)
    eng.store.transition(j.id, S.PAUSED, "engine stopped", owner_pid=None)
    eng.store.transition(j.id, S.PAUSED, "engine stopped", owner_pid=None)  # twice, as on a quit during a step
    monkeypatch.setattr(lifecycle, "settings", lambda: {"resume_on_start": False, "battery_pause": False})
    out = eng.start_up()
    assert out["paused"] == [j.id] and eng.store.get(j.id).state == S.PAUSED
    assert eng.store.resume(j.id).state == S.ASSEMBLING  # Resume continues from the step it was in
    assert "notice" not in eng.store.get(j.id).progress


def test_try_again_continues_from_the_last_finished_step(eng, tmp_path, monkeypatch):  # noqa: F811
    monkeypatch.setattr(service, "DATA_ROOT", tmp_path)
    j = working_job(eng.store, tmp_path, S.ASSEMBLING)
    zp = tmp_path / "r_results.zip"
    zp.write_bytes(b"z")
    eng.store.update(j.id, progress={"results_zip": str(zp)})
    eng.store.pause(j.id)  # paused and resumed on the way: still from its GPU results
    eng.store.resume(j.id)
    eng.store.transition(j.id, S.EVALUATING, "test")  # ~90 %
    eng.store.transition(j.id, S.FAILED, "x", error=ErrorInfo("evaluate_failed", "x", "x"))
    j2 = service.ready_to_start(eng.store, eng.store.get(j.id))
    assert j2.state == S.ASSEMBLING and j2.progress["activity"] == {"kind": "reusing"}
    eng.store.transition(j.id, S.EVALUATING, "test")
    assert "activity" not in eng.store.get(j.id).progress  # "Reusing saved work…" only while it skips
    # failed while dubbing, prepared before: no new prepare
    k = working_job(eng.store, tmp_path, S.DUBBING, "w")
    (tmp_path / "output").mkdir()
    (tmp_path / "output" / f"{k.clip_id}_job.zip").write_bytes(b"j")
    eng.store.pause(k.id)
    eng.store.transition(k.id, S.FAILED, "x", error=ErrorInfo("x", "x", "x"))
    assert service.ready_to_start(eng.store, eng.store.get(k.id)).state == S.WAITING_GPU


def test_transcription_goes_on_from_the_last_finished_chunk(tmp_path, monkeypatch):
    import numpy as np

    from kodama_engine import source

    chunks = [(0.0, 1.0), (1.0, 2.0), (2.0, 3.0)]
    monkeypatch.setattr(source, "speech_chunks", lambda x: chunks)
    asked = []

    def stt(x, lang):
        asked.append(len(asked))
        if len(asked) == 3:
            raise RuntimeError("stopped")
        return [{"start": 0.1, "end": 0.5, "text": f"t{len(asked)}"}]

    monkeypatch.setattr(source, "TRANSCRIBE", stt)
    monkeypatch.setattr(source, "translate", lambda items, *a, **k: [i.get("text", "") for i in items])
    audio = np.zeros(source.SR * 3, dtype=np.float32)
    with pytest.raises(RuntimeError):
        source.transcribe(audio, "ja", 0.0, tmp_path / "a.ass", tmp_path / "cache")
    asked.clear()
    monkeypatch.setattr(source, "TRANSCRIBE", lambda x, lang: (asked.append(1), [{"start": 0.1, "end": 0.5, "text": "t3"}])[1])
    try:
        source.transcribe(audio, "ja", 0.0, tmp_path / "a.ass", tmp_path / "cache")
    except Exception:  # noqa: BLE001 - the translation / ASS part is not what this test is about
        pass
    assert asked == [1]  # only the chunk that had not finished
    done = next((tmp_path / "cache").glob("transcribe_*.json"))
    assert [s["text"] for s in json.loads(done.read_text())] == ["t1", "t2", "t3"]

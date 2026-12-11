"""M1: pre-flight estimate from earlier runs' speed and the usage meter. No GPU, no network."""

from __future__ import annotations

import json
import time

import pytest

from kodama_engine.core import preflight
from kodama_engine.core.events import EventBus
from kodama_engine.core.store import Store
from kodama_engine.core.usage import Meter

VIDEO_S, N = 600.0, 10  # 10 one-second lines, one per minute


@pytest.fixture
def data(tmp_path):
    d = tmp_path / "data"
    lines = [{"id": i + 1, "start": 60.0 * i, "end": 60.0 * i + 2, "target": 1.0, "skip": False, "sub_text": "x"}
             for i in range(N)]
    lines.append({"id": 99, "start": 590.0, "end": 591.0, "target": 1.0, "skip": True, "sub_text": "Huh?!"})
    job = d / "work" / "clips" / "c1" / "job"
    job.mkdir(parents=True)
    (job / "lines.json").write_text(json.dumps({"duration": VIDEO_S, "lines": lines,
                                                "llm_log": [{"step": "dub script", "provider": "g", "requests": 2}]}))
    # one earlier complete run on "Test GPU" (its first and only session finished the job):
    # 300 s fixed per session (100 s model load + 200 s setup), separation 0.5 s/s (whole video
    # first), mix 0.2 s/s (per chunk), voice generation 4 s per second of speech, 1 rewrite per 10 lines.
    # A later re-run session of the same clip (huge timings) must be ignored.
    run = d / "work" / "clips" / "old" / "results"
    run.mkdir(parents=True)
    t1 = {"separation": 300.0, "mix": 120.0, "tts_generate": 40.0, "tts_load": 100.0}
    (run / "report.json").write_text(json.dumps({
        "clip_id": "old", "gpu": "Test GPU", "duration": 600.0, "partial": False, "setup": {"seconds": 200},
        "sessions": [{"gpu": "Test GPU", "minutes": 560 / 60, "timings": t1, "first_session": True, "finished": True},
                     {"gpu": "Test GPU", "minutes": 90, "timings": {"separation": 5000.0, "tts_generate": 9000.0},
                      "first_session": False, "finished": True}],
        "timings_s": {"separation": 5300.0, "mix": 120.0, "tts_generate": 9040.0, "tts_load": 100.0},
        "lines": [{"id": i, "skip": False, "gen_seconds": 4.0, "target_len": 1.0} for i in range(10)],
        "rewrites": [{"id": 1}]}))
    return d


@pytest.fixture
def job(home):
    s = Store(home / "jobs.db", bus=EventBus())
    j = s.create("/v/ep.mkv", {"full": True, "gpu_type": "Test GPU"}, clip_id="c1")
    yield j
    s.close()


def set_limits(home, colab_units: float, test_gpu_units_per_hour: float = 1.0):
    Meter().llm_limit("x")  # writes the defaults
    p = home / "limits.json"
    d = json.loads(p.read_text())
    d["gpu_quota"]["colab"]["limit"] = colab_units
    d["gpu_quota"]["colab"]["units_per_hour"]["Test GPU"] = test_gpu_units_per_hour
    p.write_text(json.dumps(d))


def test_speed_from_earlier_runs(data):
    sp = preflight.speed_for("Test GPU", data)
    assert sp.source == "1 complete earlier run(s) on Test GPU"
    assert sp.whole_per_s == pytest.approx({"separation": 0.5}) and sp.per_s == pytest.approx({"mix": 0.2})
    assert (sp.tts_per_speech_s, sp.session_fixed_s, sp.rewrite_rate) == pytest.approx((4.0, 300.0, 0.1))
    assert preflight.speed_for("Other GPU", data).source.startswith("built-in")


def test_older_reports_scaled_to_their_first_session(tmp_path):
    """Older reports only have timings summed over every session: scale them to the first
    (complete, fresh) session instead of adding re-runs up (the 211 vs 61 min bug)."""
    run = tmp_path / "work" / "clips" / "ep" / "results"
    run.mkdir(parents=True)
    (run / "report.json").write_text(json.dumps({
        "clip_id": "ep", "gpu": "Old GPU", "duration": 1000.0, "partial": False,
        "sessions": [{"gpu": "Old GPU", "minutes": 10}, {"gpu": "Old GPU", "minutes": 20}],
        "timings_s": {"separation": 600.0, "mix": 600.0, "tts_load": 0.0, "tts_generate": 600.0},
        "lines": [{"id": 1, "skip": False, "target_len": 100.0}]}))
    sp = preflight.speed_for("Old GPU", tmp_path)
    assert "scaled" in sp.source
    # 1800 s of summed stage time, first session 600 s -> everything x1/3
    assert sp.whole_per_s["separation"] == pytest.approx(0.2) and sp.tts_per_speech_s == pytest.approx(2.0)


def test_unfinished_or_resumed_runs_are_not_used(tmp_path):
    run = tmp_path / "work" / "clips" / "ep" / "results"
    run.mkdir(parents=True)
    (run / "report.json").write_text(json.dumps({
        "clip_id": "ep", "gpu": "G", "duration": 100.0, "partial": False,
        "sessions": [{"gpu": "G", "minutes": 5, "timings": {"separation": 50.0}, "first_session": True, "finished": False},
                     {"gpu": "G", "minutes": 5, "timings": {"separation": 1.0}, "first_session": False, "finished": True}]}))
    assert preflight.speed_for("G", tmp_path).source.startswith("built-in")


def test_full_estimate(home, data, job):
    e = preflight.estimate(job, data=data, llm_chain=["gemini-x"])
    # 300 fixed + 0.5*600 separation + 0.2*600 mix + 4*10 s of speech + expected retakes (15 % of the voice time) = 766 s
    assert e.prepared and e.lines == 11 and e.dubbed_lines == 10 and e.speech_s == 10.0
    assert e.gpu_minutes == round(766 / 60, 1)
    assert e.can_dub_minutes == 10.0 and e.summary.startswith("Can dub all 10 min now")
    assert e.llm_requests == 1 and e.llm_requests_done == 2 and e.llm_requests_left == 250


def test_partial_when_gpu_quota_is_short(home, data, job):
    set_limits(home, 0.4, 2.0)  # 0.4 units at 2 units/h = 720 s; manual uses Colab's units
    e = preflight.estimate(job, data=data, llm_chain=["gemini-x"])
    # whole-video work first (600 s), then 0.2 s per video second + 4.6 s per line started (4 s + expected retakes):
    # at 420 s: 600 + 84 + 7 lines * 4.6 = 716.2 -> fits; at 430 s: 600 + 86 + 8 * 4.6 = 722.8 -> does not
    assert e.can_dub_minutes == round(420 / 60, 1)
    assert e.summary.startswith("About 7 of 10 min can be dubbed today (~") and "; the rest continues automatically after " in e.summary
    assert e.gpu_hours_left == 0.2 and e.limited_by == "gpu" and e.resume_at > time.time()
    assert any("the 1st of the month" in n for n in e.notes)


def test_used_quota_reduces_what_is_left(home, data, job):
    set_limits(home, 0.5)
    Meter().record_gpu("colab", 0.3, "Test GPU")  # used this month (shared with manual)
    e = preflight.estimate(job, data=data, llm_chain=["gemini-x"])
    assert e.gpu_hours_left == 0.2 and e.can_dub_minutes == round(420 / 60, 1)


def test_unprepared_job_without_llm_quota(home, data):
    s = Store(home / "jobs.db", bus=EventBus())
    j = s.create("/v/new.mkv", {"full": True, "duration": 1200}, clip_id="new")
    Meter().record("llm", "gemini-x", 250)  # the whole daily limit
    e = preflight.estimate(j, data=data, llm_chain=["gemini-x"])
    assert not e.prepared and e.lines == 300  # 20 min at 15 lines/min
    assert e.llm_requests_left == 0 and e.llm_requests >= 5
    assert e.can_dub_minutes == 0 and e.summary.startswith("Nothing can be dubbed today: Google Gemini's daily limit")
    assert e.limited_by == "llm" and "starts automatically after" in e.summary and e.llm_tokens > 5 * 10_000
    lim = e.llm_limits[0]
    assert lim["provider"] == "gemini" and lim["requests_left"] == 0 and lim["requests_per_minute"] == 10
    s.close()

"""Dub quality: meaning first, timing with time (borrowed silence, 1.15x), the clarity check with ONE batched rewrite,
automatic retakes on the GPU worker (best take, 15 % cap, never a silent take), stronger ducking where Japanese is
heard, the retake time in the pre-flight, per-line checks + one suggested fix and POST /clarity. Fakes only: no GPU,
no real LLM, never the real glossary/ or app data."""
from __future__ import annotations

import json
import math
import sys

import numpy as np
import pytest
import soundfile as sf

from kodama_engine import adapt, clarity, glossary, llm
from kodama_engine.core import preflight, review, service
from kodama_engine.core import versions as lineversions
from kodama_engine.core.states import State
from kodama_engine.paths import COLAB_DIR
from test_m7e import H, api, eng, working_job  # noqa: F401

sys.path.insert(0, str(COLAB_DIR))
import colab_worker as w  # noqa: E402
import placement as pl  # noqa: E402

DIGIMON = [  # (source, the over-shortened dub)
    ("Haru-kun! You're here, too?", "Haru-kun, here?"),
    ("You heading home, Haru?", "Home?"),
    ("Y-Yeah, I'm fine...", "Fine..."),
]


# ---------------------------------------------------------------------- the clarity check
def test_the_digimon_lines_are_flagged_and_a_full_dub_is_not():
    assert clarity.flags(*DIGIMON[0]) == ["shortened"]  # 2 of 4 words kept
    assert clarity.flags(*DIGIMON[1]) == ["shortened", "name_lost"]
    assert clarity.flags(*DIGIMON[2]) == ["shortened"]  # one word left of three
    assert clarity.flags("Are you coming with us?", "Coming with us.") == ["question_lost"]
    assert clarity.flags("Haru-kun! You're here, too?", "Haru! You're here too?") == []
    assert clarity.flags("You heading home, Haru?", "Heading home, Haru?") == []
    assert clarity.flags("Is Kamogawa here?", "Is the coach here?", ["Kamogawa"]) == ["name_lost"]
    assert clarity.flags("What?", "Huh?") == []  # short sources may stay short


def test_word_budget_never_shrinks_a_line_to_one_or_two_words_and_counts_borrowed_time():
    ln = {"id": 1, "sub_text": "You heading home, Haru?", "target": 0.5}
    lo, hi = adapt.word_budget(ln)
    assert lo >= 3 and hi >= lo  # 60 % of 4 words, even though 0.5 s alone would allow 1-2
    assert adapt.word_budget({"id": 2, "sub_text": "Fine.", "target": 0.5})[0] == 1  # the source is that short
    plain = adapt.word_budget({"id": 3, "sub_text": "a b c d e f g h", "target": 1.0})[1]
    more = adapt.word_budget({"id": 3, "sub_text": "a b c d e f g h", "target": 1.0, "avail_s": 1.8})[1]
    assert more == round(1.8 * adapt.MAX_WPS * 1.15) and more > plain


def test_available_time_borrows_at_most_04s_each_side_and_never_another_lines_voice():
    lines = [{"id": 1, "jp_start": 1.0, "jp_end": 2.0, "target": 1.0},
             {"id": 2, "jp_start": 2.2, "jp_end": 3.0, "target": 0.8},
             {"id": 3, "jp_start": 5.0, "jp_end": 6.0, "target": 1.0}]
    a = clarity.available(lines)
    assert a[1]["before"] == 0.4 and a[1]["after"] == pytest.approx(0.075)  # half of (0.2 s gap - 0.05 s kept free)
    assert a[2]["before"] == pytest.approx(0.075) and a[2]["after"] == 0.4
    assert a[3]["available"] == pytest.approx(1.8)
    for ln, nxt in zip(lines, lines[1:]):
        assert ln["jp_end"] + a[ln["id"]]["after"] + 0.05 <= nxt["jp_start"] - a[nxt["id"]]["before"] + 1e-9


def test_the_prompt_puts_meaning_first_and_the_model_gets_the_available_time():
    assert "MEANING AND NATURAL ENGLISH COME FIRST" in adapt.SYSTEM_PROMPT and "15%" in adapt.SYSTEM_PROMPT
    assert "LENGTH IS THE TOP PRIORITY" not in adapt.SYSTEM_PROMPT
    lines = [{"id": 1, "sub_text": "You heading home, Haru?", "target": 0.6, "jp_start": 1.0, "jp_end": 1.6, "duration": 1.0},
             {"id": 2, "sub_text": "Yeah.", "target": 0.5, "jp_start": 3.0, "jp_end": 3.5, "duration": 0.8}]
    adapt.annotate_time(lines)
    p = adapt._build_payload(lines, lines)
    assert p[0]["available_s"] == pytest.approx(1.4) and p[0]["min_words"] >= 3


class Fake:
    """A fake model for the clarity rewrite: remembers how often it was asked and what it was shown."""

    def __init__(self, answer):
        self.answer, self.calls = answer, []

    def __call__(self, step, items, render, schema, **kw):
        self.calls.append((step, items, render(items), kw))
        return schema.model_validate({"lines": self.answer}), "gemini-3.8-flash"


def test_flagged_lines_are_rewritten_in_one_request_and_none_without_flags(tmp_path, monkeypatch):
    lines = [{"id": i, "sub_text": s, "target": 0.6, "jp_start": 2.0 * i, "jp_end": 2.0 * i + 0.6} for i, (s, _) in
             enumerate(DIGIMON, 1)]
    adapt.annotate_time(lines)
    results = {i: {"dub_text": d, "skip": False, "emotion_hint": ""} for i, (_, d) in enumerate(DIGIMON, 1)}
    fake = Fake([{"id": 1, "dub_text": "Haru! You're here too?"}, {"id": 2, "dub_text": "Heading home, Haru?"}])
    monkeypatch.setattr(clarity, "ASK", fake)
    by: dict[int, str] = {}
    assert adapt.clear_up(lines, results, by, tmp_path, None) == [1, 2]
    assert len(fake.calls) == 1  # ONE batched request for every flagged line
    step, items, text, kw = fake.calls[0]
    assert step in llm.QUALITY_STEPS and [x["id"] for x in items] == [1, 2, 3]
    assert all(x["available_s"] >= 0.6 for x in items) and "available_s" in text
    assert results[2]["dub_text"] == "Heading home, Haru?" and by[2] == "gemini-3.8-flash"
    # the answer is cached: the same script asks nothing again
    results2 = {i: {"dub_text": d, "skip": False, "emotion_hint": ""} for i, (_, d) in enumerate(DIGIMON, 1)}
    adapt.clear_up(lines, results2, {}, tmp_path, None)
    assert len(fake.calls) == 1 and results2[1]["dub_text"] == "Haru! You're here too?"
    # nothing flagged: no request at all
    fine = {i: {"dub_text": s, "skip": False, "emotion_hint": ""} for i, (s, _) in enumerate(DIGIMON, 1)}
    assert adapt.clear_up(lines, fine, {}, tmp_path / "x", None) == [] and len(fake.calls) == 1


def test_a_rewrite_that_is_not_clearer_is_not_kept(tmp_path, monkeypatch):
    lines = [{"id": 1, "sub_text": "You heading home, Haru?", "dub_text": "Home?", "target": 0.6}]
    monkeypatch.setattr(clarity, "ASK", Fake([{"id": 1, "dub_text": "Home?"}, {"id": 9, "dub_text": "stray"}]))
    got, _ = clarity.rewrite(lines, [1])
    assert got == {}


# ---------------------------------------------------------------------- placement: borrow time, 1.15x
def test_placement_borrows_up_to_04s_before_and_speeds_up_to_115x_without_overlapping_the_line_before():
    assert pl.MAX_EARLY == clarity.BORROW_S and pl.TEMPO_CAP == clarity.TTS_SPEEDUP and pl.VERSION == 3
    out = pl.plan([{"id": 1, "place": 0.0, "len": 0.8}, {"id": 2, "place": 2.0, "len": 3.0, "stretch": 1.0},
                   {"id": 3, "place": 4.0, "len": 1.0}])
    assert out[2]["speed"] == pytest.approx(1.15) and out[2]["start"] == pytest.approx(2.0 - 0.4)
    assert out[2]["start"] >= out[1]["start"] + out[1]["len"] + pl.GAP - 1e-6


# ---------------------------------------------------------------------- worker: automatic retakes
SR = w.SR


@pytest.fixture
def worker(tmp_path, monkeypatch):
    res = tmp_path / "res"
    (res / "lines").mkdir(parents=True)
    monkeypatch.setattr(w, "TMP", tmp_path / "tmp")
    heard: dict[str, str] = {}
    takes: dict[int, list] = {}  # id -> what each take is: ("ok"|"garbled"|"silent"|"long", ...)
    made: list[tuple[int, int | None]] = []

    def gen(tts_factory, ln, vocals, res_, sep_key, seed=None):
        i = ln["id"]
        made.append((i, seed))
        kind = takes[i].pop(0) if takes.get(i) else "ok"
        n = {"long": 3.0, "silent": 1.0}.get(kind, 1.0)
        x = np.zeros((int(n * SR), 2), np.float32) if kind == "silent" else \
            (0.2 * np.sin(np.linspace(0, 400 * n, int(n * SR)))[:, None] * np.ones(2)).astype(np.float32)
        sf.write(res_ / "lines" / f"{i}.wav", x, SR)
        heard[str(i)] = ln["dub_text"] if kind != "garbled" else "banana telephone"
        m = {"id": i, "key": w.line_key(ln, (0, 1), sep_key), "target_len": 1.0, "runon_allowed_ms": round(ln.get("runon", 0) * 1000),
             "final_len": n, "seed": seed, "warnings": []}
        (res_ / "lines" / f"{i}.json").write_text(json.dumps(m))
        return m

    monkeypatch.setattr(w, "_process_line", gen)
    monkeypatch.setattr(w, "asr", lambda items, *a: {it["id"]: heard[it["id"]] for it in items})
    monkeypatch.setattr(w.ASR, "failed", False)
    return res, takes, made, gen


def _lines(n):
    return [{"id": i, "dub_text": "This line has several words.", "place": 2.0 * i, "place_end": 2.0 * i + 1.0,
             "start": 2.0 * i, "end": 2.0 * i + 1.0, "skip": False, "runon": 0.15, "free_after": 0.9} for i in range(1, n + 1)]


def test_a_garbled_line_gets_another_take_and_the_best_one_is_kept(worker):
    res, takes, made, gen = worker
    ls = _lines(2)
    takes[1] = ["garbled", "ok"]
    metas = {l["id"]: gen(None, l, None, res, "sep") for l in ls}
    made.clear()
    done = w.retake_lines(ls, metas, res, res, "cli", np.zeros((40 * SR, 2), np.float32), "sep", None, budget=5)
    assert done == [1] and made == [(1, w.RETAKE_SEEDS[0])]  # one more take, another seed; line 2 untouched
    assert metas[1]["retakes"] == 1 and metas[1]["checks_failed"] == [] and metas[1]["retake_for"] == ["wrong_words"]
    assert "checks_failed" not in metas[2]
    saved = json.loads((res / "lines" / "1.json").read_text())
    assert saved["key"] == w.line_key(ls[0], w.ref_window(ls[0], 40 * SR), "sep")  # cached under its own key


def test_a_silent_retake_never_replaces_a_take_and_a_line_without_voice_stays_without(worker):
    res, takes, made, gen = worker
    ls = _lines(2)
    takes[1] = ["garbled", "silent", "silent"]
    metas = {1: gen(None, ls[0], None, res, "sep"),
             2: {"id": 2, "skipped": True, "failed": True, "warnings": []}}  # the first two takes made no sound
    takes[2] = ["silent", "silent"]
    w.retake_lines(ls, metas, res, res, "cli", np.zeros((40 * SR, 2), np.float32), "sep", None, budget=5)
    assert metas[1]["retakes"] == 2 and metas[1]["checks_failed"] == ["wrong_words"]  # only still failing lines flagged
    assert not w.bad_audio(res / "lines" / "1.wav")  # the earlier (audible) take is still there
    assert metas[2]["failed"] and metas[2]["checks_failed"] == ["no_voice"]
    assert not (res / "lines" / "2.wav").exists() and not (res / "lines" / "2.json").exists()


def test_a_too_long_line_gets_more_time_for_its_retake(worker):
    res, takes, made, gen = worker
    ls = _lines(1)
    takes[1] = ["long", "ok"]
    seen = []
    orig = w._process_line

    def spy(tf, ln, *a):
        seen.append(ln["runon"])
        return orig(tf, ln, *a)

    metas = {1: gen(None, ls[0], None, res, "sep")}
    w._process_line = spy
    w.retake_lines(ls, metas, res, res, "cli", np.zeros((40 * SR, 2), np.float32), "sep", None, budget=5)
    assert seen == [pytest.approx(0.55)] and ls[0]["runon"] == 0.15  # +0.4 s for the take, restored afterwards


def test_retakes_are_capped_and_the_rest_is_flagged(worker):
    res, takes, made, gen = worker
    ls = _lines(10)
    for i in range(1, 11):
        takes[i] = ["garbled", "ok"]
    metas = {l["id"]: gen(None, l, None, res, "sep") for l in ls}
    done = w.retake_lines(ls, metas, res, res, "cli", np.zeros((40 * SR, 2), np.float32), "sep", None,
                          budget=int(w.RETAKE_SHARE * len(ls)))
    assert len(done) == 1
    assert sum(1 for m in metas.values() if m.get("checks_failed")) == 9


def test_take_checks_and_scores():
    m = {"target_len": 1.0, "final_len": 1.0, "runon_allowed_ms": 150}
    assert w.take_problems(m, "This line has several words.", "This line has several words.") == []
    assert w.take_problems(m, "banana", "This line has several words.") == ["wrong_words"]
    assert w.take_problems({**m, "final_len": 2.0}, None, "x y z") == ["length"]
    assert w.take_problems({"failed": True, "skipped": True}, None, "x") == ["no_voice"]
    assert w.take_score({"failed": True, "skipped": True}, None, "x") == math.inf
    assert w.take_score(m, "This line has several", "This line has several words.") < w.take_score(m, "nope", "This line has several words.")


def test_japanese_under_the_dub_lowers_the_original_more_there():
    lines = [{"id": 1, "place": 1.0, "place_end": 2.0, "skip": False}, {"id": 2, "place": 3.0, "place_end": 4.0, "skip": False}]
    hop = 512 / 16000
    probs = np.zeros(int(5 / hop))
    probs[int(1.1 / hop):int(1.9 / hop)] = 0.9  # speech left in the background stem under line 1
    assert w.bleed_ids(lines, probs, hop) == [1]
    base = {"id": 1, "sub_text": "x", "job_text": "x", "skip": False, "place": 1.0, "place_end": 2.0, "runon": 0.1}
    assert w.chunk_key((0, 5), [base], "s") != w.chunk_key((0, 5), [{**base, "duck_extra": True}], "s")


# ---------------------------------------------------------------------- pre-flight
def test_the_preflight_includes_the_expected_retake_time():
    s = preflight._speed_for("nothing-known")
    lines = [{"id": 1, "start": 0.0, "target": 10.0}]
    with_retakes = preflight.gpu_seconds(s, lines, 60, 60)
    assert preflight.retake_seconds(s, 10.0) == pytest.approx(s.tts_per_speech_s * 10 * 0.15)
    assert with_retakes == pytest.approx(s.session_fixed_s + sum(s.whole_per_s.values()) * 60 + sum(s.per_s.values()) * 60
                                         + s.tts_per_speech_s * 10 * 1.15)


# ---------------------------------------------------------------------- the app: checks, one fix, POST /clarity
def test_one_suggested_fix_per_failing_line():
    row = {"sub_text": "You heading home, Haru?", "skip": False}
    assert service.suggest_fix([], row) is None
    assert service.suggest_fix(["no_voice"], row)["kind"] == "redub_more_time"  # not "keep": no retake failed yet
    assert service.suggest_fix(["shortened", "name_lost"], row) == {
        "kind": "redub_new_text", "label": "Re-dub with new text", "fields": {"dub_text": "You heading home, Haru?"}}
    assert service.suggest_fix(["japanese_left"], row)["fields"] == {"lower_original": True}
    assert service.suggest_fix(["wrong_words", "length"], row)["kind"] == "redub_more_time"


@pytest.fixture
def ep(eng, tmp_path, monkeypatch):  # noqa: F811
    data = tmp_path / "data"
    for mod in (service, review, lineversions):
        monkeypatch.setattr(mod, "DATA_ROOT", data)
    monkeypatch.setattr(glossary, "GLOSSARY_DIR", data / "glossary")
    j = working_job(eng.store, tmp_path, State.DONE)
    d = data / "work" / "clips" / j.clip_id
    (d / "job").mkdir(parents=True)
    (d / "results").mkdir()
    rows = [{"id": i, "start": 2.0 * i, "end": 2.0 * i + 1.2, "duration": 1.2, "target": 0.8, "jp_start": 2.0 * i,
             "jp_end": 2.0 * i + 0.8, "sub_text": s, "dub_text": dub, "character": "Haru", "skip": False}
            for i, (s, dub) in enumerate([*DIGIMON, ("Let's go to school together.", "Let's go to school together.")], 1)]
    (d / "job" / "lines.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rows}))
    rep = [dict(r) for r in rows]
    rep[2].update(retakes=2, checks_failed=["wrong_words"])
    rep[0].update(dub_text="Haru! You're here too?", retakes=1, checks_failed=["length"])
    rep[3].update(retakes=1, checks_failed=[])
    (d / "results" / "report.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rep}))
    return j


def test_lines_carry_the_failing_checks_and_one_fix(ep):
    rows = {r["id"]: r for r in service.lines(ep)["lines"]}
    assert rows[2]["checks"] == ["shortened", "name_lost"] and rows[2]["suggested_fix"]["kind"] == "redub_new_text"
    assert rows[1]["checks"] == ["length"] and rows[1]["suggested_fix"]["kind"] == "keep_original"  # retakes failed
    assert rows[1]["suggested_fix"]["reason"].startswith("Automatic retakes already tried")
    assert rows[3]["checks"] == ["wrong_words", "shortened"] and rows[3]["retakes"] == 2
    assert rows[3]["suggested_fix"]["kind"] == "redub_new_text"  # the text is the cause: new words, not a new take
    assert rows[4]["checks"] == [] and rows[4]["suggested_fix"] is None and rows[4]["retakes"] == 1
    # the suggested fix runs through the existing PATCH: lower the original voice
    out = {r["id"]: r for r in service.patch_lines(ep, [{"id": 4, "lower_original": True}])["lines"]}
    assert out[4]["pending"] and out[4]["take"]["lower_original"] is True and out[4]["suggested_fix"] is None
    rule = next(r for r in json.loads((service._overrides_path(ep)).read_text())["lines"] if r["id"] == 4)
    assert rule["duck_extra"] is True
    out = {r["id"]: r for r in service.patch_lines(ep, [{"id": 4, "lower_original": False}])["lines"]}
    assert out[4]["take"] is None
    with pytest.raises(service.BadRequest):
        service.patch_lines(ep, [{"id": 4, "lower_original": "yes"}])


def test_clarity_endpoint_proposes_rewrites_in_one_request(eng, ep, monkeypatch):  # noqa: F811
    fake = Fake([{"id": 2, "dub_text": "Heading home, Haru?"}, {"id": 3, "dub_text": "Fine."}])
    monkeypatch.setattr(clarity, "ASK", fake)

    async def go(c):
        r = await (await c.post(f"/v1/jobs/{ep.id}/clarity", headers=H, json={})).json()
        assert r["requests"] == 1 and len(fake.calls) == 1 and r["checked"] == 4
        # line 1 was already re-dubbed clearly (the report's text counts); line 3 got no clearer proposal
        assert [(x["id"], x["proposal"]) for x in r["lines"]] == [(2, "Heading home, Haru?"), (3, None)]
        assert r["lines"][0]["problems"] == ["shortened", "name_lost"] and r["lines"][0]["available_s"] >= 0.8
        only = await (await c.post(f"/v1/jobs/{ep.id}/clarity", headers=H, json={"line_ids": [4]})).json()
        assert only == {"checked": 4, "requests": 0, "model": None, "lines": []} and len(fake.calls) == 1  # no request
        bad = await c.post(f"/v1/jobs/{ep.id}/clarity", headers=H, json={"line_ids": "all"})
        assert bad.status == 400
        assert eng.store.get(ep.id).state == State.DONE and not eng.started  # no GPU, nothing runs

    api(eng, go)
    assert json.loads(service._overrides_path(ep).read_text() if service._overrides_path(ep).exists() else '{"lines": []}')["lines"] == []

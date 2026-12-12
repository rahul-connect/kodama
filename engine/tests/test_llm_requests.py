"""Fewer LLM requests: a Gemini model that ran out of its free daily quota is remembered across jobs (and handed to
the GPU worker), a round that failed only on quota is not repeated, simple steps ask flash-lite first, the name list
sends only lines that can hold a name, and the evaluator's AI judge follows the same rules."""

from __future__ import annotations

import json
import time
from types import SimpleNamespace

import pytest
from pydantic import BaseModel

from kodama_engine import adapt, evaljudge, glossary, llm
from kodama_engine import llm_providers as lp


class Lines(BaseModel):
    lines: list[str]


class E429(Exception):
    code = 429

    def __str__(self):
        return "429 RESOURCE_EXHAUSTED"


@pytest.fixture
def fake(tmp_path, monkeypatch):
    """Gemini with three models; `bad` says which ones answer 429. Returns the list of models asked."""
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "home"))
    monkeypatch.setenv("GEMINI_API_KEY", "k")
    for k in ("GROQ_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setattr(llm, "groq_key", lambda: None)
    adapt.EXHAUSTED.clear()
    asked: list[str] = []
    st = SimpleNamespace(bad=set(), asked=asked)

    def generate_content(model, contents, config):
        asked.append(model)
        if model in st.bad or "*" in st.bad:
            raise E429()
        return SimpleNamespace(parsed=Lines(lines=["ok"]), text='{"lines": ["ok"]}')

    monkeypatch.setattr(llm, "gemini", lambda: SimpleNamespace(models=SimpleNamespace(generate_content=generate_content)))
    monkeypatch.setattr(llm, "_meter", lambda *a: None)
    monkeypatch.setattr(llm.time, "sleep", lambda s: None)
    yield st
    adapt.EXHAUSTED.clear()


def ask(rounds=3, light=False):
    return llm.ask("test", ["a"], lambda p: "x", Lines, rounds=rounds, light=light)


def test_quota_out_is_remembered_across_jobs_and_not_retried(fake):
    best = llm.model_name()
    fake.bad = {best}
    _, who = ask()
    assert who != best and fake.asked.count(best) == 1
    assert best in llm.out_models()
    adapt.EXHAUSTED.clear()  # a new job (a new process): the quota file still says it is out until the reset
    assert llm.gemini_out(best)
    fake.asked.clear()
    ask()
    assert best not in fake.asked
    until = lp.out_until(f"gemini:{best}")
    assert until and until > 0


def test_a_round_that_failed_only_on_quota_is_not_repeated(fake):
    fake.bad = {"*"}
    with pytest.raises(RuntimeError):
        ask(rounds=3)
    assert len(fake.asked) == len(set(fake.asked)) == 3  # each model once, no second or third round


def test_light_steps_ask_flash_lite_first(fake):
    _, who = ask(light=True)
    assert who == llm.LITE and fake.asked == [llm.LITE]
    assert llm.chain()[0][1] != llm.LITE and llm.chain(light=True)[0][1] == llm.LITE


def test_name_list_sends_only_lines_that_can_hold_a_name():
    text = "\n".join(["What?", "Hey, Ippo!", "Hey, Ippo!", "I am fine.", "Ippo, wait!", "You saw Takamura-san?",
                      "Let's go.", "", "Run!"])
    assert glossary.name_lines(text) == ["What?", "Hey, Ippo!", "Ippo, wait!", "You saw Takamura-san?", "Run!"]
    # (a one-word shout may be a name: "Ippo!"; it costs a few tokens, so it stays)


def test_word_range_repair_only_when_far_off():
    ln = {"duration": 2.0, "target": 2.0}
    lo, hi = adapt.word_budget(ln)
    assert not adapt.far_off(ln, " ".join(["w"] * (hi + 1)))
    assert adapt.far_off(ln, " ".join(["w"] * (hi + 2)))


def test_ai_judge_skips_models_out_of_quota(fake, tmp_path, monkeypatch):
    for m in [evaljudge.model_name(), *evaljudge.FALLBACK_MODELS]:
        llm.mark_gemini_out(m)
    monkeypatch.setattr(evaljudge, "_client", lambda: (_ for _ in ()).throw(AssertionError("no request expected")))
    for n in ("a.mp4", "b.mp4"):
        (tmp_path / n).write_bytes(b"x")
    line = {"id": 1, "start": 0.0, "end": 1.0, "sub_text": "s", "dub_text": "d"}
    assert evaljudge.judge(tmp_path / "a.mp4", tmp_path / "b.mp4", [line], tmp_path) == ({}, "failed")


def test_speaker_warning_for_gemini_quota_has_reset_time_and_details(fake):
    from kodama_engine import characters

    for m in [llm.model_name(), *adapt.FALLBACK_MODELS]:
        llm.mark_gemini_out(m)
    w = characters.check([{"id": i, "character": "unknown"} for i in range(8)], "failed: grouping by voice only")["warning"]
    assert w["message"] == "Gemini's free limit for today is used up, so speakers couldn't be named."
    assert w["action"].startswith("Kodama will name them automatically after it resets")
    assert w["code"] == "llm_quota" and w["retry_at"] > time.time()
    assert "RESOURCE_EXHAUSTED" not in w["message"] + w["action"]


def test_engine_names_speakers_again_after_the_reset(tmp_path, monkeypatch):
    """A finished job with a quota speaker warning is prepared again once after `retry_at`; lines whose speaker
    changed come back pending, and `named_again` lists them."""
    from kodama_engine import server
    from kodama_engine.core import runner as runner_mod
    from kodama_engine.core import service
    from kodama_engine.core.states import State
    from kodama_engine.core.store import Store

    data = tmp_path / "data"
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "home"))
    monkeypatch.setattr(service, "DATA_ROOT", data)
    store = Store()
    j = store.create("/v/ep.mkv", {"full": True}, None, "colab", "ep_full")
    for st in (State.PREPARING, State.WAITING_GPU, State.DUBBING, State.ASSEMBLING, State.EVALUATING, State.DONE):
        store.transition(j.id, st, "test")
    clip = data / "work" / "clips" / "ep_full"
    (clip / "job").mkdir(parents=True)
    (clip / "results").mkdir()
    lines = [{"id": i, "start": i, "end": i + 1, "sub_text": f"s{i}", "dub_text": f"d{i}", "character": "unknown"}
             for i in (1, 2, 3)]
    warn = {"message": "m", "action": "a", "code": "llm_quota", "retry_at": time.time() - 5}
    (clip / "job" / "lines.json").write_text(json.dumps({"clip_id": "ep_full", "lines": lines,
                                                         "speakers": {"source": "none", "warning": warn}}))
    (clip / "results" / "report.json").write_text(json.dumps({"clip_id": "ep_full", "lines": lines}))

    calls = []

    def step(self, job, cmd, args, expect):  # the re-prepare: speakers named now
        calls.append((cmd, args[-1], expect))
        named = [{**l, "character": "Ippo" if l["id"] != 3 else "unknown"} for l in lines]
        (clip / "job" / "lines.json").write_text(json.dumps({"clip_id": "ep_full", "lines": named,
                                                             "speakers": {"source": "language model", "warning": None}}))
        return 0, ""

    monkeypatch.setattr(runner_mod.Runner, "step", step)
    eng = server.Engine("t")
    try:
        assert eng.auto_name_speakers(now=time.time() - 3600) == []  # before the reset: nothing
        assert eng.auto_name_speakers() == [j.id]
        eng.threads[j.id].join(10)
        assert calls == [("prepare", "--redo-weak", State.DONE)]
        assert eng.auto_name_speakers() == []  # once per job
        got = service.lines(store.get(j.id))
        # v1.0.5: names are labels (voices come from each line's own audio): the new names show, nothing is re-dubbed
        assert [r["character"] for r in got["lines"]] == ["Ippo", "Ippo", "unknown"]
        assert got["speakers"]["named_again"]["changed"] == []
        assert [r["id"] for r in got["lines"] if r.get("pending")] == []
    finally:
        eng.shutdown(5)

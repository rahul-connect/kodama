"""M7e part 1: model quality grades, the "best model isn't available" rule (quality steps only), lines written by a
lower-grade model + "Improve n lines", translation style per series, "What happened?" (scrubbed log lines). Fakes only:
no network, no GPU, no real LLM, never the real glossary/ or app data."""
from __future__ import annotations

import asyncio
import json
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic import BaseModel

from kodama_engine import adapt, glossary, llm, server
from kodama_engine import llm_providers as lp
from kodama_engine.core import explain, improve, review, service, style
from kodama_engine.core import runner as runner_mod
from kodama_engine.core import versions as lineversions
from kodama_engine.core.events import ErrorInfo, public_error
from kodama_engine.core.states import State
from kodama_engine.core.store import Store

S = State
TOKEN = "t" * 32
H = {"Authorization": f"Bearer {TOKEN}"}


class Lines(BaseModel):
    lines: list[str]


class E429(Exception):
    code = 429

    def __str__(self):
        return "429 RESOURCE_EXHAUSTED"


@pytest.fixture
def llms(tmp_path, monkeypatch):
    """Gemini (3 models) + Groq, both fake. `bad`: Gemini models that answer 429. Returns who was asked."""
    monkeypatch.setenv("GEMINI_API_KEY", "AIzaFAKEFAKEFAKEFAKEFAKEFAKE12345")
    monkeypatch.setenv("GROQ_API_KEY", "gsk_fakefakefakefakefake")
    for k in ("OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "KODAMA_LLM_POLICY", "KODAMA_LLM_FIRST"):
        monkeypatch.delenv(k, raising=False)
    adapt.EXHAUSTED.clear()
    st = SimpleNamespace(bad=set(), asked=[])

    def generate_content(model, contents, config):
        st.asked.append(model)
        if model in st.bad or "*" in st.bad:
            raise E429()
        return SimpleNamespace(parsed=Lines(lines=["ok"]), text='{"lines": ["ok"]}')

    def chat_json(system, user, schema, key, **kw):
        st.asked.append("groq")
        return {"lines": ["from groq"]}

    monkeypatch.setattr(llm, "gemini", lambda: SimpleNamespace(models=SimpleNamespace(generate_content=generate_content)))
    monkeypatch.setattr(llm.groq_rest, "chat_json", chat_json)
    monkeypatch.setattr(llm, "_meter", lambda *a: None)
    monkeypatch.setattr(llm.time, "sleep", lambda s: None)
    yield st
    adapt.EXHAUSTED.clear()
    llm.GROQ_OUT.clear()


def gemini_models():
    return [m for k, m in llm.configured_models() if k == "gemini"]


# ---------------------------------------------------------------------- grades
def test_each_model_has_a_quality_grade_from_our_tests():
    assert lp.grade("gemini", "gemini-3.8-flash") == ("best", True)
    assert lp.grade("gemini", "gemini-3.5-flash-lite") == ("basic", True)
    assert lp.grade("groq", "openai/gpt-oss-120b") == ("good", True)
    assert lp.grade("anthropic", "claude-sonnet-5-5")[0] == "best"
    assert lp.grade("openai", "gpt-5-mini")[0] == "good"
    assert lp.grade("openrouter", "meta-llama/llama-3.1-8b-instruct")[0] == "basic"
    assert lp.grade_of_label("groq/openai/gpt-oss-120b") == "good"
    assert lp.rank("best") > lp.rank("good") > lp.rank("basic") > lp.rank(None)


def test_settings_show_grades_and_the_fallback_setting(llms):
    d = lp.describe()
    by = {p["id"]: p for p in d["providers"]}
    assert by["gemini"]["grade"] == "best" and by["gemini"]["grade_tested"] is True
    assert by["groq"]["grade"] == "good"
    assert d["fallback"] == "ask"  # the default
    lp.put_settings({"fallback": "wait"})
    assert lp.describe()["fallback"] == "wait"
    with pytest.raises(lp.BadSettings):
        lp.put_settings({"fallback": "sometimes"})


# ---------------------------------------------------------------------- the rule
def test_only_quality_steps_stop_when_the_best_model_is_out(llms):
    llms.bad = {"*"}  # every Gemini model answers 429 (out until the reset)
    with pytest.raises(llm.BestUnavailable) as e:
        llm.ask("dub script", ["a"], lambda p: "x", Lines)
    info = e.value.info
    assert info["next"] == {"provider": "groq", "label": f"groq/{llm.groq_rest.MODEL}", "grade": "good"}
    assert info["best_grade"] == "best" and info["policy"] == "ask"
    assert info["reason"] == "daily_limit" and info["reason_text"] == "Google Gemini's free daily limit is used up"
    assert info["reset_at"] > time.time()
    assert "groq" not in llms.asked  # Groq was not used without the user's OK
    # a step that works with any model just goes on
    out, prov = llm.ask("speaker attribution", ["a"], lambda p: "x", Lines)
    assert prov.startswith("groq/") and out.lines == ["from groq"]


def test_continue_setting_and_a_picked_provider_go_on_unattended(llms, monkeypatch):
    llms.bad = {"*"}
    lp.put_settings({"fallback": "continue"})
    assert llm.ask("dub script", ["a"], lambda p: "x", Lines)[1].startswith("groq/")
    lp.put_settings({"fallback": "ask"})
    monkeypatch.setenv("KODAMA_LLM_FIRST", "groq")  # the user picked Groq for this job
    assert llm.ask("dub script", ["a"], lambda p: "x", Lines)[1].startswith("groq/")
    monkeypatch.delenv("KODAMA_LLM_FIRST")
    monkeypatch.setenv("KODAMA_LLM_POLICY", "continue")  # "Continue with Groq" for this job
    assert llm.ask("translate subtitles", ["a"], lambda p: "x", Lines)[1].startswith("groq/")


def test_the_best_model_answers_normally(llms):
    out, prov = llm.ask("dub script", ["a"], lambda p: "x", Lines)
    assert prov == llm.model_name() and llms.asked == [llm.model_name()]


# ---------------------------------------------------------------------- the job waits / asks
def working_job(store: Store, tmp_path: Path, state=S.PREPARING, options=None):
    f = tmp_path / "Ep 01.mkv"
    f.write_bytes(b"x")
    j = store.create(str(f), options or {}, str(tmp_path / "out"), "colab", clip_id="Ep 01_full")
    for s in (S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING, S.DONE):
        if j.state == state:
            break
        j = store.transition(j.id, s)
    return j


CHOICE = {"step": "dub script", "best": "gemini-3.8-flash", "best_grade": "best", "reason": "daily_limit",
          "reason_text": "Google Gemini's free daily limit is used up",
          "next": {"provider": "groq", "label": "groq/openai/gpt-oss-120b", "grade": "good"},
          "others": [], "reset_at": int(time.time()) + 3600, "policy": "ask"}


@pytest.fixture
def eng(monkeypatch):
    e = server.Engine(TOKEN)
    e.started = []
    monkeypatch.setattr(e, "run_job", e.started.append)
    return e


def test_a_quality_step_without_the_best_model_pauses_with_the_choice(eng, tmp_path):
    j = working_job(eng.store, tmp_path)
    r = runner_mod.Runner(eng.store, echo=False)
    out = "Gemini dub script...\nLLM_CHOICE_JSON " + json.dumps(CHOICE) + "\nRuntimeError: dub script: (LLM_CHOICE)\n"
    err = r.step_error("prepare", 1, out, j)
    assert err.code == "llm_choice"
    j = r.fail(j.id, err)
    assert j.state == S.PAUSED
    # v1.0.4: ask, then continue with the next model after 5 minutes (the default)
    info = j.progress["llm_choice"]
    assert info["next"]["grade"] == "good"
    assert abs(info["continue_at"] - (time.time() + 300)) < 5
    assert j.progress["resume_reason"] == "llm_choice" and j.progress["resume_at"] == info["continue_at"]
    assert j.progress["notice"]["message"].startswith("Waiting for your choice: Google Gemini's free daily limit is "
                                                      "used up. Continues with the next model at ")
    assert "busy" not in j.progress["notice"]["message"]
    assert eng.auto_resume(now=info["continue_at"] - 1) == []  # still asking
    # nobody answers: it continues with the next model (its lines are tagged; "Improve n lines" later)
    assert eng.auto_resume(now=info["continue_at"] + 1) == [j.id]
    j = eng.store.get(j.id)
    assert "llm_choice" not in j.progress and j.options["llm_policy"] == "continue"
    assert runner_mod.llm_env(j)["KODAMA_LLM_POLICY"] == "continue"


def test_the_ask_timeout_setting_and_the_best_model_back_first(eng, tmp_path, llms):
    assert lp.settings()["ask_timeout_min"] == 5 and lp.describe()["ask_timeout_min"] == 5
    lp.put_settings({"ask_timeout_min": 15})
    assert lp.settings()["ask_timeout_min"] == 15
    for bad in (2, "5", True, None):
        with pytest.raises(lp.BadSettings):
            lp.put_settings({"ask_timeout_min": bad})
    soon = {**CHOICE, "reset_at": int(time.time()) + 120}  # the best model is back before 15 min
    j = working_job(eng.store, tmp_path)
    r = runner_mod.Runner(eng.store, echo=False)
    j = r.fail(j.id, r.step_error("prepare", 1, "LLM_CHOICE_JSON " + json.dumps(soon) + "\n(LLM_CHOICE)", j))
    assert abs(j.progress["llm_choice"]["continue_at"] - (time.time() + 900)) < 5
    assert j.progress["resume_at"] == soon["reset_at"]
    assert eng.auto_resume(now=soon["reset_at"] + 1) == [j.id]
    assert eng.store.get(j.id).options.get("llm_policy") is None  # the best model writes it


def test_the_wait_setting_pauses_without_asking(eng, tmp_path):
    j = working_job(eng.store, tmp_path)
    r = runner_mod.Runner(eng.store, echo=False)
    out = "LLM_CHOICE_JSON " + json.dumps({**CHOICE, "policy": "wait"}) + "\n(LLM_CHOICE)"
    j = r.fail(j.id, r.step_error("prepare", 1, out, j))
    assert j.state == S.PAUSED and j.progress["resume_reason"] == "llm_best" and "llm_choice" not in j.progress


def test_the_jobs_choice_reaches_its_steps():
    j = SimpleNamespace(options={"llm_policy": "continue", "llm_first": "groq"})
    assert runner_mod.llm_env(j) == {"KODAMA_LLM_POLICY": "continue", "KODAMA_LLM_FIRST": "groq"}
    assert runner_mod.llm_env(SimpleNamespace(options={})) == {}


def api(e, fn):
    from aiohttp.test_utils import TestClient, TestServer

    async def go():
        c = TestClient(TestServer(server.make_app(e)))
        await c.start_server()
        try:
            await fn(c)
        finally:
            await c.close()

    asyncio.run(go())


def test_answering_the_choice(eng, tmp_path, llms):
    r = runner_mod.Runner(eng.store, echo=False)

    def paused():
        j = working_job(eng.store, tmp_path)
        return r.fail(j.id, r.step_error("prepare", 1, "LLM_CHOICE_JSON " + json.dumps(CHOICE) + "\n(LLM_CHOICE)", j))

    a, b, c_ = paused(), paused(), paused()

    async def go(c):
        got = await (await c.get(f"/v1/jobs/{a.id}", headers=H)).json()
        assert got["llm_choice"]["next"]["provider"] == "groq" and got["resume_reason"] == "llm_choice"
        bad = await c.post(f"/v1/jobs/{a.id}/llm-choice", headers=H, json={"choice": "provider", "provider": "openai"})
        assert bad.status == 400  # not set up
        await c.post(f"/v1/jobs/{a.id}/llm-choice", headers=H, json={"choice": "continue"})
        ja = eng.store.get(a.id)
        assert ja.options["llm_policy"] == "continue" and ja.state != S.PAUSED and a.id in eng.started
        await c.post(f"/v1/jobs/{b.id}/llm-choice", headers=H, json={"choice": "provider", "provider": "groq"})
        assert eng.store.get(b.id).options["llm_first"] == "groq"
        w = await (await c.post(f"/v1/jobs/{c_.id}/llm-choice", headers=H, json={"choice": "wait"})).json()
        assert w["resume_reason"] == "llm_best" and w["llm_choice"] is None and w["state"] == "paused"
        assert w["resume_at"] == CHOICE["reset_at"]  # Wait: for the best model, not the ask timeout
        again = await c.post(f"/v1/jobs/{c_.id}/llm-choice", headers=H, json={"choice": "continue"})
        assert again.status == 409

    api(eng, go)


# ---------------------------------------------------------------------- lines by a lower-grade model
def fake_script(monkeypatch, answers: list[str], seen: list | None = None):
    """llm.ask for the dub script: the provider of each call from `answers`; dub text = subtitle."""
    calls = iter(answers)

    def ask(step, items, render, schema, **kw):
        if seen is not None:
            seen.append(kw.get("system") or "")
        return schema(lines=[{"id": p["id"], "dub_text": p.get("text") or p.get("subtitle") or "x", "skip": False,
                              "emotion_hint": "calm"} for p in items]), next(calls)

    monkeypatch.setattr(llm, "ask", ask)


LINES = [{"id": i, "sub_text": t, "start": i * 3.0, "end": i * 3.0 + 2.0, "duration": 2.0, "target": 2.0}
         for i, t in enumerate(["Ippo-san, wait for me now.", "Let us go to the gym now.", "Okay okay right now."], 1)]


def test_each_line_says_which_model_wrote_it(tmp_path, monkeypatch, llms):
    fake_script(monkeypatch, ["gemini-3.5-flash-lite"])
    out = adapt.adapt_lines([dict(x) for x in LINES], tmp_path / "cache")
    assert {ln["script_by"] for ln in out} == {"gemini-3.5-flash-lite"}
    # from the cache too
    fake_script(monkeypatch, [])
    again = adapt.adapt_lines([dict(x) for x in LINES], tmp_path / "cache")
    assert [ln["script_by"] for ln in again] == ["gemini-3.5-flash-lite"] * 3
    # --redo-weak (Improve): the lower-grade batch is written again by the best model
    fake_script(monkeypatch, ["gemini-3.8-flash"])
    better = adapt.adapt_lines([dict(x) for x in LINES], tmp_path / "cache", redo=True)
    assert {ln["script_by"] for ln in better} == {"gemini-3.8-flash"}


def clip(tmp_path, monkeypatch, j, script_by: list[str]):
    data = tmp_path / "data"
    for mod in (service, review, lineversions):
        monkeypatch.setattr(mod, "DATA_ROOT", data)
    monkeypatch.setattr(glossary, "GLOSSARY_DIR", data / "glossary")
    d = data / "work" / "clips" / j.clip_id
    (d / "job").mkdir(parents=True)
    (d / "results").mkdir()
    rows = [{**ln, "dub_text": ln["sub_text"], "character": "Ippo", "script_by": b} for ln, b in zip(LINES, script_by)]
    (d / "job" / "lines.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rows}))
    (d / "results" / "report.json").write_text(json.dumps({"clip_id": j.clip_id, "lines": rows}))
    return d


def test_improve_is_offered_once_a_better_model_answers(eng, tmp_path, monkeypatch, llms):
    j = working_job(eng.store, tmp_path, S.DONE)
    clip(tmp_path, monkeypatch, j, ["gemini-3.5-flash-lite", "groq/openai/gpt-oss-120b", "gemini-3.8-flash"])
    got = service.lines(j)
    by = {r["id"]: r for r in got["lines"]}
    assert by[1]["script_grade"] == "basic" and by[1]["lower_grade"]
    assert by[2]["script_grade"] == "good" and by[2]["lower_grade"]
    assert by[3]["script_grade"] == "best" and not by[3]["lower_grade"]
    assert got["improve"] == {"count": 2, "line_ids": [1, 2], "model": llm.model_name(), "grade": "best"}
    # while the best model is out, nothing is offered (Groq could only improve the flash-lite line)
    for m in gemini_models():
        llm.mark_gemini_out(m)
    assert improve.offer(j, got["lines"]) == {"count": 1, "line_ids": [1], "model": f"groq/{llm.groq_rest.MODEL}",
                                             "grade": "good"}


def test_improve_api_redubs_only_those_lines(eng, tmp_path, monkeypatch, llms):
    j = working_job(eng.store, tmp_path, S.DONE)
    clip(tmp_path, monkeypatch, j, ["gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-3.8-flash"])

    async def go(c):
        o = await (await c.get(f"/v1/jobs/{j.id}/improve", headers=H)).json()
        assert o["count"] == 1 and o["line_ids"] == [1] and o["grade"] == "best" and o["estimate"]["total_s"] > 0
        r = await c.post(f"/v1/jobs/{j.id}/improve", headers=H)
        assert r.status == 202
        jj = eng.store.get(j.id)
        assert jj.state == S.QUEUED and jj.progress["redub_lines"] == [1] and jj.progress["improve"] is True
        assert "--redo-weak" in runner_mod.prepare_args(jj)

    api(eng, go)


# ---------------------------------------------------------------------- translation style
def test_style_default_keeps_the_prompt_and_every_cache_key():
    assert style.system_prompt(adapt.SYSTEM_PROMPT, None) == adapt.SYSTEM_PROMPT
    assert style.system_prompt(adapt.SYSTEM_PROMPT, dict(style.DEFAULT)) == adapt.SYSTEM_PROMPT
    assert adapt._digest(LINES) == adapt._digest(LINES, dict(style.DEFAULT))
    keep = {"honorifics": "keep"}
    p = style.system_prompt(adapt.SYSTEM_PROMPT, keep)
    assert "Drop Japanese honorifics" not in p and "KEEP Japanese honorifics" in p
    assert adapt._digest(LINES, keep) != adapt._digest(LINES)
    f = style.system_prompt(adapt.SYSTEM_PROMPT, {"register": "formal", "language": "strong"})
    assert "formal, polite English" in f and "strong language is fine" in f


def test_style_is_used_by_the_script(tmp_path, monkeypatch, llms):
    seen: list[str] = []
    fake_script(monkeypatch, ["gemini-3.8-flash"], seen)
    adapt.adapt_lines([dict(x) for x in LINES], tmp_path / "c", style={"honorifics": "keep", "register": "formal"})
    assert "KEEP Japanese honorifics" in seen[0] and "formal" in seen[0]


def test_affected_lines():
    rows = [{**ln, "skip": False} for ln in LINES]
    assert style.affected(rows, {}, {"honorifics": "keep"}) == [1]
    assert style.affected(rows, {}, {"register": "formal"}) == [1, 2, 3]
    assert style.affected(rows, {}, {}) == []


def test_style_api_offers_a_redub_and_never_starts_one(eng, tmp_path, monkeypatch, llms):
    j = working_job(eng.store, tmp_path, S.DONE)
    clip(tmp_path, monkeypatch, j, ["gemini-3.8-flash"] * 3)
    name = glossary.series_for("Ep 01")
    sid = "s_" + glossary.slug(name)

    async def go(c):
        missing = await c.get(f"/v1/series/{sid}/style", headers=H)
        assert missing.status == 404  # no glossary yet …
        got = await (await c.get(f"/v1/series/{sid}/style", headers=H, params={"name": name})).json()
        assert got["style"] == style.DEFAULT  # … unless named (a new series on the add-video card)
        bad = await c.put(f"/v1/series/{sid}/style", headers=H, json={"name": name, "honorifics": "maybe"})
        assert bad.status == 400
        put = await (await c.put(f"/v1/series/{sid}/style", headers=H, json={"name": name, "honorifics": "keep"})).json()
        assert put["style"]["honorifics"] == "keep"
        assert [(x["job"], x["line_ids"]) for x in put["redub"]] == [(j.id, [1])] and put["redub"][0]["estimate"]
        assert eng.store.get(j.id).state == S.DONE and not eng.started  # nothing re-dubbed by itself
        assert json.loads(glossary.series_path(name).read_text())["style"]["honorifics"] == "keep"
        same = await (await c.put(f"/v1/series/{sid}/style", headers=H, json={"honorifics": "keep"})).json()
        assert same["redub"] == []
        r = await c.post(f"/v1/series/{sid}/style/redub", headers=H, json={"jobs": [{"job": j.id, "line_ids": [1]}]})
        assert r.status == 202 and eng.store.get(j.id).progress["redub_lines"] == [1]
        acts = await (await c.get("/v1/actions", headers=H)).json()
        assert "set_translation_style" in {a["id"] for a in acts["actions"]}

    api(eng, go)


# ---------------------------------------------------------------------- What happened?
LOG = """
===== 2026-12-10 10:00:00 prepare --video /Users/someone/Movies/Grandma Dies 03.mkv --full
Cutting the audio...
Reading /Users/someone/Movies/Grandma Dies 03.mkv
  dub script: gemini-3.8-flash: ClientError: 403 PERMISSION_DENIED key=AIzaSyA1234567890abcdefghijklmnopqrs
  contact someone@example.com, token: abcdef1234567890 https://colab.research.google.com/x?authuser=me@x.com
  Authorization: Bearer ya29.a0AfH6SMBxyzxyzxyzxyzxyz
  C:\\Users\\someone\\Videos\\x.mkv not found
RuntimeError: dub script: no provider answered (ClientError: 403)
"""


def test_scrub_removes_keys_tokens_emails_and_paths(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "AIzaSyA1234567890abcdefghijklmnopqrs")
    t = explain.scrub(LOG, ["Grandma Dies 03", "someone"])
    for bad in ("AIza", "someone", "example.com", "abcdef1234567890", "ya29", "/Users", "C:\\", "Grandma", "https://"):
        assert bad not in t, bad
    assert "403 PERMISSION_DENIED" in t and "no provider answered" in t


def failed(eng, tmp_path):
    j = working_job(eng.store, tmp_path)
    return eng.store.transition(j.id, S.FAILED, "x", error=ErrorInfo(
        "llm_unavailable", "No LLM provider answered.", "Start the job again later.", "details"))


def test_explain_sends_only_scrubbed_lines_and_falls_back_without_an_llm(eng, tmp_path, monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "AIzaSyA1234567890abcdefghijklmnopqrs")
    j = failed(eng, tmp_path)
    sent = []

    def ask(step, items, render, schema, **kw):
        sent.append(render(items))
        return schema(explanation="Gemini refused the key.", steps=["Open Settings → AI services", "Press Try again"]), "g"

    monkeypatch.setattr(explain, "ASK", ask)
    out = explain.explain(j, LOG)
    assert out["source"] == "llm" and out["steps"][1] == "Press Try again" and out["provider"] == "g"
    text = sent[0]
    assert "403 PERMISSION_DENIED" in text
    for bad in ("AIza", "someone", "example.com", "/Users", "ya29", "Ep 01", str(tmp_path)):
        assert bad not in text, bad
    assert out["sent"] and all("AIza" not in s for s in out["sent"])

    def no_llm(*a, **kw):
        raise RuntimeError("explain failure: no language model is set up (LLM_NONE)")

    monkeypatch.setattr(explain, "ASK", no_llm)
    plain = explain.explain(j, LOG)
    pub = public_error(j.error)  # the job's own plain message, as the app shows it anyway
    assert plain == {"source": "plain", "explanation": pub["message"], "steps": [pub["action"]], "provider": None,
                     "sent": []}


def test_explain_api(eng, tmp_path, monkeypatch):
    j = failed(eng, tmp_path)
    monkeypatch.setattr(explain, "ASK", lambda *a, **kw: (_ for _ in ()).throw(RuntimeError("down")))

    async def go(c):
        out = await (await c.post(f"/v1/jobs/{j.id}/explain", headers=H)).json()
        assert out["source"] == "plain" and out["explanation"]

    api(eng, go)


def test_the_real_reason_is_named(llms, monkeypatch):
    """A per-minute limit or a provider that is down is not called "busy" or a daily limit."""
    best = [("gemini", llm.model_name())]
    llm.EXHAUSTED.clear()
    assert llm.why_out(best, {best[0]: RuntimeError("503 UNAVAILABLE")}) == (
        "down", "Google Gemini isn't answering right now")
    class E429(Exception):
        code = 429
    monkeypatch.setattr(lp, "out_until", lambda k: None)
    assert llm.why_out(best, {best[0]: E429("429 RESOURCE_EXHAUSTED per minute")})[0] == "minute_limit"
    monkeypatch.setattr(lp, "out_until", lambda k: time.time() + 40)
    assert llm.why_out(best, {})[1] == "Google Gemini's per-minute limit is reached"
    monkeypatch.setattr(lp, "out_until", lambda k: time.time() + 6 * 3600)
    assert llm.why_out(best, {})[0] == "daily_limit"
    assert llm.why_out([("groq", "x")], {})[1] == "Groq's free daily limit is used up"

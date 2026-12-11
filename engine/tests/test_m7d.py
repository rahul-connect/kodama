"""M7d: language-model providers (the user's order, only set-up ones, OpenAI-compatible / Anthropic clients,
429 handling, local server detection, tests), the LLM API, the self-check + repair, and every GPU combination
ending in a plain error instead of a crash."""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest
from pydantic import BaseModel

from kodama_engine import llm, llm_providers as lp, server
from kodama_engine.core import health, usage
from kodama_engine.core.events import ErrorInfo, public_error
from kodama_engine.core.states import State
from kodama_engine.providers import gpu as gpus
from test_api import H, TOKEN, client, run  # noqa: F401
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

KEYS = ("GEMINI_API_KEY", "GROQ_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY",
        "CUSTOM_LLM_API_KEY")


@pytest.fixture(autouse=True)
def clean(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path / "home"))
    for k in KEYS:
        monkeypatch.delenv(k, raising=False)
    from kodama_engine.providers import remote

    monkeypatch.setattr(remote, "DATA_ROOT", tmp_path / "nodata", raising=False)
    monkeypatch.setattr(llm, "DATA_ROOT", tmp_path / "nodata")
    monkeypatch.setattr(llm, "OUT", set())
    monkeypatch.setattr(llm, "GROQ_OUT", set())
    monkeypatch.setattr(llm, "EXHAUSTED", set())


class Lines(BaseModel):
    lines: list[dict]


class Item(BaseModel):
    id: int
    text: str


class Items(BaseModel):
    lines: list[Item]


# ------------------------------------------------------------------ a tiny OpenAI-compatible server
class Fake(BaseHTTPRequestHandler):
    calls: list[dict] = []
    mode = "ok"

    def log_message(self, *a):
        pass

    def _send(self, code, body, headers=None):
        raw = json.dumps(body).encode()
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.endswith("/api/tags"):
            return self._send(200, {"models": [{"name": "qwen3:8b"}]})
        if self.path.endswith("/models"):
            return self._send(200, {"data": [{"id": "qwen3:8b"}, {"id": "llama3.2"}]})
        self._send(404, {})

    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Fake.calls.append({"body": b, "auth": self.headers.get("Authorization")})
        if Fake.mode == "no_schema" and b["response_format"]["type"] == "json_schema":
            return self._send(400, {"error": {"message": "response_format json_schema is not supported"}})
        if Fake.mode == "quota":
            return self._send(429, {"error": {"message": "daily limit"}}, {"Retry-After": "7200"})
        items = json.loads(b["messages"][-1]["content"])
        ans = {"lines": [{"id": i["id"], "text": "EN " + i["text"]} for i in items]}
        self._send(200, {"choices": [{"message": {"content": "```json\n" + json.dumps(ans) + "\n```"}}]})


@pytest.fixture
def fake_server():
    Fake.calls, Fake.mode = [], "ok"
    srv = HTTPServer(("127.0.0.1", 0), Fake)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    yield f"http://127.0.0.1:{srv.server_port}"
    srv.shutdown()


def ask_items():
    return llm.ask("test", [{"id": 1, "text": "konnichiwa"}], lambda p: json.dumps(p), Items)


# ------------------------------------------------------------------ chain
def test_chain_follows_the_users_order_and_only_set_up_providers(monkeypatch):
    assert llm.chain() == []
    with pytest.raises(RuntimeError, match="LLM_NONE"):
        ask_items()
    monkeypatch.setenv("GROQ_API_KEY", "g")
    monkeypatch.setenv("GEMINI_API_KEY", "x")
    old = [llm.label(*c) for c in llm.chain()]  # the default: as before M7d
    assert old[2] == "groq/openai/gpt-oss-120b" and old[-1] == llm.LITE and len(old) == 4
    monkeypatch.setenv("ANTHROPIC_API_KEY", "a")
    lp.put_settings({"order": ["anthropic", "groq"], "models": {"anthropic": "claude-x"}})
    assert [llm.label(*c) for c in llm.chain()] == ["anthropic/claude-x", "groq/openai/gpt-oss-120b"]
    s = lp.settings()
    assert s["off"] and "gemini" in s["off"] and s["order"] == ["anthropic", "groq"]
    lp.put_settings({"order": ["custom", "gemini"], "custom": {"url": "http://127.0.0.1:11434/v1", "model": "qwen3:8b"}})
    labels = [llm.label(*c) for c in llm.chain()]
    assert labels[0] == "custom/qwen3:8b" and labels[-1] == llm.LITE
    with pytest.raises(lp.BadSettings):
        lp.put_settings({"order": ["nope"]})
    with pytest.raises(lp.BadSettings):
        lp.put_settings({"custom": {"url": "ftp://x"}})


def test_own_server_answers_through_ask_and_falls_back_to_json_mode(fake_server):
    lp.put_settings({"order": ["custom"], "custom": {"url": fake_server + "/v1", "model": "qwen3:8b"}})
    out, who = ask_items()
    assert who == "custom/qwen3:8b" and out.lines[0].text == "EN konnichiwa"
    assert Fake.calls[0]["auth"] is None  # no key needed for a local server
    assert usage.Meter().llm_family_today("custom") == 1  # metered like every other provider
    Fake.mode, Fake.calls = "no_schema", []
    out, _ = ask_items()
    assert [c["body"]["response_format"]["type"] for c in Fake.calls] == ["json_schema", "json_object"]
    assert "JSON schema" in Fake.calls[1]["body"]["messages"][0]["content"]


def test_a_long_429_takes_the_provider_out_until_it_resets(fake_server, monkeypatch):
    monkeypatch.setenv("OPENROUTER_API_KEY", "k")
    monkeypatch.setitem(lp.KINDS["openrouter"], "base", fake_server + "/v1")
    lp.put_settings({"order": ["openrouter"]})
    Fake.mode = "quota"
    with pytest.raises(RuntimeError, match="no provider answered"):
        ask_items()
    until = lp.out_until("openrouter")
    assert until and until > __import__("time").time() + 3600
    assert Fake.calls[0]["auth"] == "Bearer k" and Fake.calls[0]["body"]["model"] == "openai/gpt-oss-120b:free"
    assert llm.chain() == []  # skipped until the quota comes back
    monkeypatch.setattr(llm, "OUT", set())
    assert llm.chain() == []  # also in a new run (the state is on disk)


def test_anthropic_uses_one_forced_tool(monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-ant")
    lp.put_settings({"order": ["anthropic"]})
    seen = {}

    def post(url, headers, body, timeout=180):
        seen.update(url=url, headers=headers, body=body)
        return {"content": [{"type": "tool_use", "input": {"lines": [{"id": 1, "text": "Hello"}]}}]}

    monkeypatch.setattr(lp, "_post", post)
    out, who = ask_items()
    assert who == "anthropic/claude-haiku-5-5" and out.lines[0].text == "Hello"
    assert seen["url"].endswith("/v1/messages") and seen["headers"]["x-api-key"] == "sk-ant"
    assert seen["body"]["tool_choice"] == {"type": "tool", "name": "Items"}
    assert "$defs" not in json.dumps(seen["body"]["tools"][0]["input_schema"])


def test_local_servers_are_detected_and_tested(fake_server, monkeypatch):
    monkeypatch.setattr(lp, "LOCAL_SERVERS", ({"id": "ollama", "name": "Ollama", "probe": fake_server + "/api/tags",
                                               "url": fake_server + "/v1"},
                                              {"id": "lmstudio", "name": "LM Studio", "probe": "http://127.0.0.1:9/v1/models",
                                               "url": "http://127.0.0.1:9/v1"}))
    found = lp.detect_local()
    assert found == [{"id": "ollama", "name": "Ollama", "url": fake_server + "/v1", "models": ["qwen3:8b"]}]
    assert lp.test("custom")["code"] == "not_set_up"
    lp.put_settings({"custom": {"url": fake_server + "/v1", "model": "mistral"}})
    r = lp.test("custom")
    assert r["code"] == "model_missing" and "qwen3:8b" in r["action"]
    lp.put_settings({"custom": {"url": fake_server + "/v1", "model": "qwen3:8b"}})
    assert lp.test("custom")["ok"]
    lp.put_settings({"custom": {"url": "http://127.0.0.1:9/v1", "model": "x"}})
    assert lp.test("custom")["code"] == "unreachable"
    assert lp.test("openai")["code"] == "key_missing"


def test_llm_api_and_quality_note(monkeypatch):
    async def go():
        c = await client(server.Engine(token=TOKEN))
        try:
            d = await (await c.get("/v1/llm", headers=H)).json()
            ids = [p["id"] for p in d["providers"]]
            assert ids[:2] == ["gemini", "groq"] and set(ids) == set(lp.KINDS) and d["ready"] == []
            g = d["providers"][0]
            assert g["limits"]["rpd"] == 250 and "250 a day" in g["limits_text"] and g["free"]
            r = await c.put("/v1/llm", headers=H, json={"order": ["custom"], "custom": {"url": "http://localhost:11434/v1",
                                                                                         "model": "qwen3:8b"}})
            d = await r.json()
            cu = d["providers"][0]
            assert cu["id"] == "custom" and cu["local"] and "worse" in cu["quality_note"] and d["ready"] == ["custom"]
            assert [p["on"] for p in d["providers"]].count(True) == 1
            r = await c.put("/v1/llm", headers=H, json={"order": "x"})
            assert r.status == 400 and (await r.json())["error"]["code"] == "bad_option"
            r = await c.get("/v1/llm/local", headers=H)
            assert "servers" in await r.json()
            r = await c.post("/v1/providers/anthropic/test", headers=H)
            assert (await r.json())["code"] == "key_missing"
        finally:
            await c.close()

    run(go())


def test_no_language_model_is_explained_plainly():
    e = public_error({"code": "llm_key_missing", "message": "x", "action": "y"})
    assert "No language model is set up" in e["message"] and "Language models" in e["action"]
    from kodama_engine.core.runner import KNOWN
    import re

    hit = next(k for k in KNOWN if re.search(k[0], "dub script: no language model is set up (LLM_NONE)"))
    assert hit[1] == "llm_key_missing"


def test_mac_rewrites_use_the_users_providers(monkeypatch):
    from kodama_engine import rewrite_requests

    def ask(step, items, render, schema, **kw):
        return schema(lines=[{"id": 3, "dub_text": "Go now."}]), "openai/gpt-5-mini"

    monkeypatch.setattr(llm, "ask", ask)
    out = rewrite_requests.answer({"rewrite_requests": [{"id": 3, "current": "Go go go now right now", "min_words": 1,
                                                          "max_words": 3}]}, log=lambda m: None)
    assert out == [{"id": 3, "from": "Go go go now right now", "to": "Go now.", "model": "openai/gpt-5-mini"}]


# ------------------------------------------------------------------ self-check
def test_health_reports_and_repairs_the_model(monkeypatch, tmp_path):
    import vad

    monkeypatch.setattr(vad, "models_dir", lambda: tmp_path / "models")
    h = health.check()
    assert [p["id"] for p in h["problems"]] == ["vad_model"] and h["ok"]  # minor: downloads by itself when used

    def fake_session():
        p = tmp_path / "models" / "silero_vad.onnx"
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(b"0" * 200_000)

    fake_session.cache_clear = lambda: None
    monkeypatch.setattr(vad, "_session", fake_session)
    r = health.repair(["vad_model"])
    assert r["fixed"] == ["vad_model"] and r["problems"] == []
    monkeypatch.setattr(health, "_tool_ok", lambda name: name != "ffprobe")
    h = health.check()
    assert not h["ok"] and h["problems"][0]["id"] == "ffprobe" and h["problems"][0]["repair"] == "runtime"


# ------------------------------------------------------------------ every GPU combination
def test_no_gpu_provider_can_run_it_ends_in_a_plain_error(setup):  # noqa: F811
    store, use = setup

    class Missing(FakeRemote):
        def check(self):
            raise gpus.GPUProviderError(ErrorInfo("colab_cli_missing", "The Colab tool is not installed.", "Install it."))

    class NoQuota(FakeRemote):
        def check(self):
            raise gpus.GPUProviderError(ErrorInfo("gpu_quota_exhausted", "No Kaggle hours left.", "Wait."))

    j, r = use(Missing("colab", [["done"]]))
    from _pytest.monkeypatch import MonkeyPatch

    mp = MonkeyPatch()
    mp.setitem(gpus.PROVIDERS, "kaggle", lambda: NoQuota("kaggle", [["done"]]))
    try:
        store.update(j.id, options={**j.options, "gpu_fallback": ["kaggle"]})
        r.run(j.id)
        j = store.get(j.id)
        # M7d part 2: out of quota everywhere = wait for the reset and continue by itself (test_m7d2.py)
        assert j.state == State.PAUSED and j.progress["resume_reason"] == "gpu" and j.progress["notice"]["message"]
    finally:
        mp.undo()

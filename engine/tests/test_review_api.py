"""M5 review endpoints: media (tracks, chapters, line offset), evaluator flags on lines, name
pronunciations per series (pending lines, never re-voted), re-dub estimate, re-dub of fixed lines."""

from __future__ import annotations

import json
import re

from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from kodama_engine import glossary, server
from kodama_engine.core import progress, review, timings
from kodama_engine.core.states import State
from kodama_engine.providers import gpu as gpus


def test_review_flow(api):  # noqa: F811
    data = api["data"]
    mp = api["monkeypatch"]
    mp.setattr(review, "DATA_ROOT", data)
    mp.setattr(glossary, "GLOSSARY_DIR", data / "glossary")  # never the real glossary/
    prov = FakeRemote("colab", [["setup", "dubbing", "done"], ["setup", "dubbing", "done"]])
    mp.setitem(gpus.PROVIDERS, "colab", lambda: prov)

    async def go():
        eng = server.Engine(TOKEN)
        c = await client(eng)
        try:
            r = await c.post("/v1/jobs", headers=H, json={"files": [api["video"]], "options": {"gpu": "colab", "evaluate": False}})
            jid = (await r.json())["jobs"][0]["id"]
            r = await c.get(f"/v1/jobs/{jid}/media", headers=H)
            assert r.status == 404 and (await r.json())["error"]["code"] == "no_output"
            await c.post(f"/v1/jobs/{jid}/start", headers=H)
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]

            # media: the player's tracks, chapters, offset
            m = await (await c.get(f"/v1/jobs/{jid}/media", headers=H)).json()
            assert m["file"] == j["output"] and m["duration_s"] > 0 and not m["partial"] and m["dub_end_s"] is None
            assert m["audio"][0]["dub"] and m["audio"][0]["default"] and len(m["audio"]) >= 2
            assert any(s["dub"] for s in m["subtitles"]) and isinstance(m["line_offset_s"], float)
            assert all(set(ch) == {"title", "start_s", "end_s"} for ch in m["chapters"])

            # evaluator flags + what was heard
            ls = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            assert not ls["evaluated"] and ls["series"]["id"].startswith("s_") and ls["characters"]
            first = next(x for x in ls["lines"] if not x["skip"])
            ev = data / "work" / "clips" / j["clip_id"] / "eval"
            ev.mkdir(parents=True)
            (ev / "metrics.json").write_text(json.dumps({"v1": {"mkv": j["output"], "lines": {str(first["id"]): {
                "heard": "something else", "wer": 0.6, "start_off_ms": 400, "end_off_ms": 20,
                "judge": {"emotion_match": 2, "naturalness": 3},
                "issues": ["WER 60%", "timing +400/+20 ms", "judge E2/N3"]}}}}))
            ls = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            row = next(x for x in ls["lines"] if x["id"] == first["id"])
            assert ls["evaluated"] and row["heard"] == "something else"
            # strong problems are flags; a 0.4 s timing slip is only a hint
            assert row["flags"] == ["wrong_words", "weak_delivery"] and row["hints"] == ["timing"]

            # names: a word of the first line becomes a series name
            word = next(w for w in re.findall(r"[A-Za-z]{3,}", first["dub_text"]))
            stem = review.stem(eng.store.get(jid))
            g = glossary.load(stem)
            g["names"][word] = {"tts": word, "status": "ok", "kind": "person"}
            glossary.save(stem, g)
            nm = await (await c.get(f"/v1/jobs/{jid}/names", headers=H)).json()
            mine = next(n for n in nm["names"] if n["name"] == word)
            assert mine["set_by"] == "auto" and first["id"] in mine["lines"]
            r = await c.patch(f"/v1/jobs/{jid}/names", headers=H, json={"names": [{"name": word, "say": "Zorblax"}]})
            assert r.status == 200
            mine = next(n for n in (await r.json())["names"] if n["name"] == word)
            assert mine == {**mine, "say": "Zorblax", "set_by": "you"}
            assert glossary.load(stem)["names"][word]["status"] == "user"
            glossary.choose_spellings(stem)  # the automatic vote leaves the user's spelling alone
            assert glossary.load(stem)["names"][word]["tts"] == "Zorblax"
            row = next(x for x in (await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json())["lines"] if x["id"] == first["id"])
            assert row["pending"]
            r = await c.patch(f"/v1/jobs/{jid}/names", headers=H, json={"names": [{"name": "Nobody", "say": "x"}]})
            assert r.status == 400 and (await r.json())["error"]["code"] == "bad_name"
            r = await c.patch(f"/v1/jobs/{jid}/names", headers=H, json={"names": [{"name": word, "say": " "}]})
            assert r.status == 400

            # estimate, then one re-dub run with a text fix + keep-original + the name
            other = next(x for x in ls["lines"] if x["id"] != first["id"] and not x["skip"])
            await c.patch(f"/v1/jobs/{jid}/lines", headers=H, json={"lines": [{"id": other["id"], "skip": True}]})
            est = await (await c.get(f"/v1/jobs/{jid}/redub?line_ids={first['id']},{other['id']}", headers=H)).json()
            assert est["lines"] == 2 and est["total_s"] >= est["setup_s"] > 0 and est["summary"].startswith("About")
            assert est["calibrated_from"] >= 1  # the first (fake) run is a real run of this provider
            assert abs(sum(est["stages"].values()) - est["total_s"]) <= 1
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [first["id"], other["id"]]})
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            assert len(prov.starts) == 2
            saved = timings._load()  # noqa: SLF001
            assert saved[-1]["kind"] == "redub" and saved[-1]["lines"] == 2 and saved[-1]["provider"] == "colab"
            assert set(saved[-1]["stages"]) >= {"preparing", "waiting_gpu", "dubbing", "assembling"}
            rows = {x["id"]: x for x in (await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json())["lines"]}
            assert not rows[first["id"]].get("pending") and rows[other["id"]]["skip"] and not rows[other["id"]].get("pending")

            # back to automatic
            r = await c.patch(f"/v1/jobs/{jid}/names", headers=H, json={"names": [{"name": word, "say": None}]})
            mine = next(n for n in (await r.json())["names"] if n["name"] == word)
            assert mine["set_by"] == "auto" and mine["say"] == word
        finally:
            await c.close()
            eng.shutdown(5)

    run(go())


def test_flag_severity_uses_the_characters_own_baseline():
    """A voice that always scores low is not flagged on every line: only a clear outlier is a flag."""
    src = [{"id": i, "character": "Ippo"} for i in range(1, 9)] + [{"id": 9, "character": "Kamogawa"}]
    sims = {1: .42, 2: .28, 3: .55, 4: .10, 5: .37, 6: .50, 7: .48, 8: .29, 9: .28}
    metrics = {i: {"voice_sim": v, "speaker": "Ippo" if i < 9 else "Kamogawa",
                   "issues": [f"voice sim {v:.2f}"] if v < .3 else []} for i, v in sims.items()}
    metrics[9]["issues"].append("loudness +5.0 dB")
    base = review.baselines(src, metrics)
    got = {ln["id"]: review.line_flags(ln, metrics[ln["id"]], False, base) for ln in src}
    assert got[4] == (["voice_mismatch"], [])  # 0.10 vs Ippo's median ~0.40
    assert got[2] == ([], ["voice_mismatch"]) and got[8] == ([], ["voice_mismatch"])  # near the baseline
    assert got[9] == ([], ["voice_mismatch", "loudness"])  # one line is its own baseline
    # length: a big overrun is strong, a small one a hint; a disputed speaker is always a hint
    long = {"id": 1, "needs_rewrite": {"problem": "too long", "target_s": 1.0, "got_s": 1.6}}
    short = {"id": 1, "needs_rewrite": {"problem": "too long", "target_s": 1.0, "got_s": 1.1}}
    assert review.line_flags(long, {}, True, {}) == (["too_long"], ["wrong_voice?"])
    assert review.line_flags(short, {}, False, {}) == ([], ["too_long"])


def test_redub_eta_starts_at_the_estimate_and_counts_down():
    """The time left of a running re-dub uses the re-dub's own plan, so it never jumps above the estimate."""
    class J:
        state, resume_state, gpu_provider = State.PREPARING, None, "colab"
        options = {"duration": 80.0, "evaluate": True}
        progress = {"plan": {"preparing": 4, "waiting_gpu": 400, "dubbing": 200, "assembling": 3, "evaluating": 80}}

    t0 = 1000.0
    hist = [{"from_state": "queued", "to_state": "preparing", "ts": t0}]
    first = progress.overall(J(), hist, 9999, 9999, now=t0)  # a stale whole-dub pre-flight is ignored
    assert first["eta_s"] == 687
    j = J()
    j.state = State.WAITING_GPU
    hist.append({"from_state": "preparing", "to_state": "waiting_gpu", "ts": t0 + 4})
    etas = [progress.overall(j, hist, now=t0 + 4 + x)["eta_s"] for x in (0, 100, 300, 600)]
    assert etas == sorted(etas, reverse=True) and etas[0] <= first["eta_s"]


def test_calibration_from_the_job_history(tmp_path, monkeypatch):
    """Runs from before timings.json existed are read from the state history; paused runs are not used."""
    class J:
        id, gpu_provider, options = "j1", "colab", {"duration": 80}

    h = [{"to_state": "queued", "ts": 0, "note": "created"}, {"to_state": "preparing", "ts": 1},
         {"to_state": "waiting_gpu", "ts": 6}, {"to_state": "dubbing", "ts": 400}, {"to_state": "assembling", "ts": 830},
         {"to_state": "evaluating", "ts": 833}, {"to_state": "done", "ts": 900},
         {"to_state": "queued", "ts": 5000, "note": "re-dub 1 line(s)"}, {"to_state": "preparing", "ts": 5001},
         {"to_state": "waiting_gpu", "ts": 5005}, {"to_state": "dubbing", "ts": 5411},
         {"to_state": "assembling", "ts": 5610}, {"to_state": "evaluating", "ts": 5613}, {"to_state": "done", "ts": 5693},
         {"to_state": "queued", "ts": 9000, "note": "re-dub 2 line(s)"}, {"to_state": "preparing", "ts": 9001},
         {"to_state": "paused", "ts": 9002}, {"to_state": "preparing", "ts": 20000}, {"to_state": "waiting_gpu", "ts": 20004},
         {"to_state": "dubbing", "ts": 20500}, {"to_state": "assembling", "ts": 20700},
         {"to_state": "evaluating", "ts": 20703}, {"to_state": "done", "ts": 20780}]

    class Store:
        def list(self):
            return [J()]

        def history(self, _):
            return h

    monkeypatch.setattr(timings, "path", lambda: tmp_path / "timings.json")
    segs = timings.segments(J(), h)
    assert [(s["kind"], s["lines"], s["clean"]) for s in segs] == [("full", None, True), ("redub", 1, True), ("redub", 2, False)]
    cal = timings.calibrate(Store(), "colab")
    assert cal["runs"] == 2 and cal["redubs"] == 1 and cal["setup_s"] == 400
    assert cal["mac"]["evaluating"] == 80 and cal["gpu_fixed_s"] == 191
    assert timings.calibrate(Store(), "kaggle") is None

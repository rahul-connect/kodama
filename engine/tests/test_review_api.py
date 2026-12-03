"""M5 review endpoints: media (tracks, chapters, line offset), evaluator flags on lines, name
pronunciations per series (pending lines, never re-voted), re-dub estimate, re-dub of fixed lines."""

from __future__ import annotations

import json
import re

from test_api import H, TOKEN, api, client, run, wait_state  # noqa: F401  (fixture)
from test_remote import FakeRemote, setup  # noqa: F401  (fixture)

from dubpoc import glossary, server
from dubpoc.core import review
from dubpoc.providers import gpu as gpus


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
                "heard": "something else", "issues": ["WER 60%", "timing +400/+20 ms", "judge E2/N3"]}}}}))
            ls = await (await c.get(f"/v1/jobs/{jid}/lines", headers=H)).json()
            row = next(x for x in ls["lines"] if x["id"] == first["id"])
            assert ls["evaluated"] and row["heard"] == "something else"
            assert {"wrong_words", "timing", "weak_delivery"} <= set(row["flags"])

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
            r = await c.post(f"/v1/jobs/{jid}/redub", headers=H, json={"line_ids": [first["id"], other["id"]]})
            assert r.status == 202
            j = await wait_state(c, jid, {"done", "failed"})
            assert j["state"] == "done", j["error"]
            assert len(prov.starts) == 2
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

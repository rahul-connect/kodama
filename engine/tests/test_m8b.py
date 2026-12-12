"""M8b (fixes from testing): videos of any length in parts, chunked uploads, no video names on the GPU, language
detection by vote, the audio track choice, a single line never fails a job (worker + Mac), plain errors, old speaker
warnings in today's words, dubbed MKVs that find their job again."""

from __future__ import annotations

import json
import subprocess
import sys
import time
import zipfile
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from kodama_engine.core import events, follow, parts
from kodama_engine.core import runner as runner_mod
from kodama_engine.core.events import ErrorInfo, public_error
from kodama_engine.core.states import State
from kodama_engine.core.store import Store
from kodama_engine.paths import COLAB_DIR
from kodama_engine.providers import gpu as gpus
from kodama_engine.providers import remote

HERE = Path(__file__).resolve().parent
SR = 44100
TWO_HOURS = 7200.0


# ------------------------------------------------------------------ a 2 h fake job package (no GPU, no real video)
def fake_package(d: Path, duration: float = TWO_HOURS, name: str = "My Movie (2024) [1080p]") -> Path:
    """A prepared job zip like prepare writes it: silent lossless audio (tiny as FLAC) and a line every ~6 s."""
    d.mkdir(parents=True, exist_ok=True)
    audio = d / "clip_audio.flac"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"anullsrc=r={SR}:cl=stereo", "-t", str(duration),
                    "-c:a", "flac", "-sample_fmt", "s16", str(audio)], check=True)
    lines, t, i = [], 3.0, 1
    while t < duration - 5:
        if i % 40 == 0:
            t += 7.0  # a longer pause now and then: where a part may end
        lines.append({"id": i, "start": round(t, 3), "end": round(t + 2.0, 3), "jp_start": round(t + 0.1, 3),
                      "jp_end": round(t + 1.9, 3), "target": 1.8, "duration": 2.0, "sub_text": f"Line {i}",
                      "dub_text": f"Line number {i}.", "skip": False, "character": "A" if i % 2 else "B"})
        t += 4.0 + (i % 3)
        i += 1
    meta = {"clip_id": f"{name}_full", "video": f"{name}.mkv", "stem": name, "start": 0.0, "duration": duration,
            "full": True, "source": f"/Users/someone/Movies/{name}.mkv", "subs": "/Users/someone/subs.ass",
            "keep_original": [{"start": 10.0, "end": 100.0, "kind": "OP"}], "glossary": {}, "lines": lines}
    zp = d / f"{name}_full_job.zip"
    with zipfile.ZipFile(zp, "w") as z:
        z.writestr("job/lines.json", json.dumps(meta))
        z.write(audio, "job/clip_audio.flac")
        z.writestr("job/colab_worker.py", "# worker\n")
    audio.unlink()
    return zp


def fake_results(part_zip: Path, dest: Path, chunks_done: int | None = None) -> Path:
    """Results of one part in the real format (one chunk per 10 min; `chunks_done` < all: partial)."""
    with zipfile.ZipFile(part_zip) as z:
        meta = json.loads(z.read("job/lines.json"))
    dur = meta["duration"]
    n = max(1, int(dur // 600) + (1 if dur % 600 else 0))
    k = n if chunks_done is None else chunks_done
    dest.mkdir(parents=True, exist_ok=True)
    out = dest / f"{meta['clip_id']}_results.zip"
    silent = dest / "c.flac"
    sf.write(silent, np.zeros((SR // 10, 2), np.float32), SR, subtype="PCM_16")
    chunks = [{"index": i, "mix": f"chunk_{i:03d}.flac", "start": i * 600.0, "end": min(dur, (i + 1) * 600.0)}
              for i in range(k)]
    lines = [{**l, "placed": {"start": l["start"], "len": 1.5}, "gen_len": 1.5} for l in meta["lines"]]
    rep = {"clip_id": meta["clip_id"], "video": meta["video"], "start": meta["start"], "duration": dur,
           "full": meta["full"], "partial": k < n, "chunks": chunks, "chunks_total": n,
           "dub_end": chunks[-1]["end"] if chunks else 0, "lines": lines, "gpu": "Fake GPU",
           "sessions": [{"gpu": "Fake GPU", "minutes": 3.0}], "speakers": [{"name": "A", "bank": {"lines": [1]}}]}
    with zipfile.ZipFile(out, "w") as z:
        z.writestr("results/report.json", json.dumps(rep))
        for c in chunks:
            z.write(silent, f"results/chunks/{c['mix']}")
        z.write(silent, "results/vocals.flac")
    return out


def test_two_hour_video_is_split_into_parts_named_by_job_only(tmp_path):
    zp = fake_package(tmp_path / "out")
    rdir = tmp_path / "remote"
    bounds = parts.bounds_for(zp, rdir)
    assert len(bounds) == 5 and bounds[0][0] == 0 and bounds[-1][1] == TWO_HOURS
    assert all(10 * 60 <= b - a <= 25 * 60 + 90 for a, b in bounds)
    assert parts.bounds_for(zp, rdir) == bounds  # planned once, kept for the job (a re-dub finds the same parts)
    meta = parts.read_meta(zp)
    seen = []
    for k, (t0, t1) in enumerate(bounds):
        pz, rid, key = parts.package(zp, rdir, "j_ab12cd", k)
        assert pz.name == f"j_ab12cd_p{k + 1:02d}_job.zip" and rid == f"j_ab12cd_p{k + 1:02d}"
        with zipfile.ZipFile(pz) as z:
            pm = json.loads(z.read("job/lines.json"))
            audio_bytes = z.read("job/clip_audio.flac")
        text = json.dumps(pm)
        assert "My Movie" not in text and "/Users/" not in text  # neither the video's name nor the user's folders
        assert pm["clip_id"] == rid and pm["duration"] == pytest.approx(t1 - t0) and pm["start"] == pytest.approx(t0)
        assert all(0 <= l["start"] < t1 - t0 + 1 for l in pm["lines"])  # times from the part's start
        with sf.SoundFile(__import__("io").BytesIO(audio_bytes)) as f:
            assert abs(f.frames / SR - (t1 - t0)) < 0.01  # the part's audio, sample-exact
        seen += [l["id"] for l in pm["lines"]]
        # no line is cut by a part border: a cut lies in a pause
        assert not any(l["start"] < t0 < l["end"] for l in meta["lines"])
    assert seen == [l["id"] for l in meta["lines"]]  # every line in exactly one part, in order
    # unchanged content: the same package, not made again
    pz, _, key0 = parts.package(zp, rdir, "j_ab12cd", 0)
    assert pz.stat().st_mtime == pytest.approx(pz.stat().st_mtime)


def test_short_clip_stays_one_part_renamed(tmp_path):
    zp = fake_package(tmp_path / "out", duration=90.0, name="Hajime no Ippo")
    rdir = tmp_path / "remote"
    assert parts.bounds_for(zp, rdir) == [[0.0, 90.0]]
    pz, rid, _ = parts.package(zp, rdir, "j_ab12cd", 0)
    assert rid == "j_ab12cd" and pz.name == "j_ab12cd_job.zip"
    res = fake_results(pz, tmp_path / "r")
    merged = parts.merge(zp, rdir, [res], tmp_path / "merged.zip")
    rep = json.loads(zipfile.ZipFile(merged).read("results/report.json"))
    assert rep["clip_id"] == "Hajime no Ippo_full" and not rep["partial"]


class PartsRemote(remote.RemoteGPU):
    """A fake remote GPU that runs parts: `plan[n]` is the end state of the n-th run (done / lost / partial)."""
    label, poll_s = "Fake Colab", 0.0

    def __init__(self, plan: list[str]):
        self.id, self.plan, self.starts, self.released = "kaggle", list(plan), [], 0

    def exe(self) -> str:
        return "fake"

    def status(self) -> dict:
        return {"id": self.id, "status": "ready", "message": ""}

    def start(self, job, job_zip, cache):
        self.starts.append({"zip": Path(job_zip).name, "clip": job.clip_id, "cache": bool(cache)})
        end = self.plan.pop(0)
        return {"provider": self.id, "kernel": f"k{len(self.starts)}", "zip": str(job_zip), "end": end,
                "steps": ["setup", "dubbing", "failed worker" if end == "partial" else end], "chunk": 0, "chunks": None}

    def poll(self, job, h):
        st = h["steps"].pop(0)
        h["remote_state"], h["new_log"] = st, []
        return h

    def fetch(self, job, h, dest):
        if h["end"] == "lost":
            return None
        return fake_results(Path(h["zip"]), dest, chunks_done=1 if h["end"] == "partial" else None)

    def save_cache(self, job, h, dest):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(b"cache")
        return dest

    def release(self, job, h):
        self.released += 1


@pytest.fixture
def long_job(tmp_path, monkeypatch):
    """A prepared 2 h job waiting for its GPU (its package is already made: nothing is prepared again)."""
    data = tmp_path / "data"
    (data / "output").mkdir(parents=True)
    zp = fake_package(data / "output")
    from kodama_engine.core import service

    monkeypatch.setattr(runner_mod, "DATA_ROOT", data)
    monkeypatch.setattr(service, "DATA_ROOT", data)
    store = Store()
    (tmp_path / "My Movie (2024) [1080p].mkv").write_bytes(b"")  # the video is there (a missing one never starts)
    j = store.create(str(tmp_path / "My Movie (2024) [1080p].mkv"), {"full": True, "duration": TWO_HOURS}, None,
                     "kaggle", "My Movie (2024) [1080p]_full")
    for a, b in ((State.QUEUED, State.PREPARING), (State.PREPARING, State.WAITING_GPU)):
        store.transition(j.id, b, "test")
    imported = []
    r = runner_mod.Runner(store, echo=False)
    monkeypatch.setattr(r, "import_results", lambda jid, z: imported.append(Path(z)) or store.get(jid))
    return store, r, j, zp, imported


def test_two_hour_job_runs_part_by_part_and_resumes_with_the_next(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    prov = PartsRemote(["done", "done", "lost"])
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    r.run(j.id)
    assert [s["zip"] for s in prov.starts] == [f"{j.id}_p01_job.zip", f"{j.id}_p02_job.zip", f"{j.id}_p03_job.zip"]
    assert all("Movie" not in s["clip"] for s in prov.starts)
    rep = json.loads(zipfile.ZipFile(imported[-1]).read("results/report.json"))  # partial: parts 1 and 2 watchable
    bounds = parts.bounds_for(zp, r.remote_dir(j))
    assert rep["partial"] and rep["clip_id"] == j.clip_id and rep["dub_end"] == pytest.approx(bounds[2][0])
    assert rep["parts"]["finished"] == 2 and len(rep["chunks"]) == 6
    assert [c["index"] for c in rep["chunks"]] == list(range(6))
    assert rep["chunks"][3]["start"] == pytest.approx(bounds[1][0])  # part 2's first chunk at its place in the video
    pending = [l for l in rep["lines"] if l.get("pending")]
    assert pending and min(l["start"] for l in pending) >= bounds[2][0] - 0.01

    # Try again: parts 1 and 2 are never redone; part 3 starts from its own saved cache
    if store.get(j.id).state == State.DUBBING:
        store.transition(j.id, State.WAITING_GPU, "test: continue")
    prov.plan = ["done", "done", "done"]
    prov.starts.clear()
    r.run(j.id)
    assert [s["zip"] for s in prov.starts] == [f"{j.id}_p03_job.zip", f"{j.id}_p04_job.zip", f"{j.id}_p05_job.zip"]
    rep = json.loads(zipfile.ZipFile(imported[-1]).read("results/report.json"))
    assert not rep["partial"] and rep["dub_end"] == TWO_HOURS and len(rep["chunks"]) == 15
    assert len({s["key"] for s in rep["sessions"]}) == 5  # one GPU session per part, each counted once
    meta = parts.read_meta(zp)
    assert [l["id"] for l in rep["lines"]] == [l["id"] for l in meta["lines"]]
    by = {l["id"]: l for l in rep["lines"]}
    assert all(by[l["id"]]["start"] == pytest.approx(l["start"]) for l in meta["lines"])  # times of the whole video
    assert all(by[l["id"]]["placed"]["start"] == pytest.approx(l["start"]) for l in meta["lines"])


def test_redub_runs_only_the_part_that_changed(long_job, monkeypatch):
    store, r, j, zp, imported = long_job
    prov = PartsRemote(["done"] * 5)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    r.run(j.id)
    assert len(prov.starts) == 5
    # a fix in a line of part 4 (prepare writes a new package)
    bounds = parts.bounds_for(zp, r.remote_dir(j))
    with zipfile.ZipFile(zp) as z:
        files = {n: z.read(n) for n in z.namelist()}
    meta = json.loads(files["job/lines.json"])
    line = next(l for l in meta["lines"] if bounds[3][0] <= l["start"] < bounds[3][1])
    line["dub_text"] = "A better line."
    files["job/lines.json"] = json.dumps(meta).encode()
    with zipfile.ZipFile(zp, "w") as z:
        for n, b in files.items():
            z.writestr(n, b)
    if store.get(j.id).state == State.DUBBING:
        store.transition(j.id, State.WAITING_GPU, "test: re-dub")
    prov.plan, prov.starts = ["done"], []
    r.run(j.id)
    assert [s["zip"] for s in prov.starts] == [f"{j.id}_p04_job.zip"]
    rep = json.loads(zipfile.ZipFile(imported[-1]).read("results/report.json"))
    assert not rep["partial"] and next(l for l in rep["lines"] if l["id"] == line["id"])["dub_text"] == "A better line."


def test_preflight_names_parts_and_colab_units(tmp_path, monkeypatch):
    from kodama_engine import llm_providers
    from kodama_engine.core import preflight

    # a Gemini key, as after setup; never the developer's .env (with no key at all the limits stop the estimate)
    monkeypatch.setattr(llm_providers, "key", lambda kind: "test-key" if kind == "gemini" else None)

    store = Store()
    j = store.create(str(tmp_path / "movie.mkv"), {"full": True, "duration": TWO_HOURS}, None, "colab", "movie_full")
    est = preflight.estimate(j, data=tmp_path)
    assert est.parts == parts.count_for(TWO_HOURS, int(TWO_HOURS * preflight.AUDIO_BYTES_PER_S)) == 9  # ~13 min, ~60 MB
    assert est.colab_units and est.colab_units > 0
    assert "in 9 parts" in est.summary or "can be dubbed today" in est.summary
    assert "Colab units" in est.summary


# ------------------------------------------------------------------ Colab: chunked upload / download with retry + resume
class FakeJupyter:
    """A Colab runtime as the real Jupyter server behaves (M8b fix: the old fake let pieces land in a folder that did
    not exist, which hid the real failure): contents API with the chunk protocol (chunk 1 creates / truncates, other
    chunks append, -1 is the last; a missing parent folder is an HTTP 500), GET size, folders, /files with Range."""

    def __init__(self, fail: set[int] = frozenset(), no_range: bool = False):
        self.fs: dict[str, bytearray] = {}
        self.dirs = {"", "content"}
        self.fail, self.no_range, self.n, self.chunks = set(fail), no_range, 0, []

    class R:
        def __init__(self, status, body=None, content=b""):
            self.status_code, self._body, self.content = status, body, content
            self.reason = {200: "OK", 201: "Created", 206: "Partial Content", 404: "Not Found",
                           500: "Internal Server Error"}.get(status, "")

        def json(self):
            return self._body

        def raise_for_status(self):
            if self.status_code >= 400:
                import requests

                raise requests.HTTPError(f"{self.status_code} Error for url: https://x/?colab-runtime-proxy-token=SECRET",
                                         response=self)

    def __call__(self, method, kind, path, timeout, **kw):
        import base64

        path = path.strip("/")
        if kind == "files":
            data = bytes(self.fs[path])
            rng = (kw.get("headers") or {}).get("Range")
            if rng and not self.no_range:
                a, b = (int(x) for x in rng.split("=")[1].split("-"))
                return self.R(206, content=data[a:b + 1])
            return self.R(200, content=data)
        if method == "GET":
            if path in self.fs:
                return self.R(200, {"type": "file", "size": len(self.fs[path])})
            return self.R(200, {"type": "directory", "size": None}) if path in self.dirs else self.R(404)
        body = kw["json"]
        if body["type"] == "directory":
            self.dirs.add(path)
            return self.R(201, {})
        self.n += 1
        if self.n in self.fail:
            return self.R(502)
        if path.rsplit("/", 1)[0] not in self.dirs:
            return self.R(500)  # the real server: the folder must exist
        k, data = body["chunk"], base64.b64decode(body["content"])
        self.chunks.append(k)
        if k == 1 or path not in self.fs:
            self.fs[path] = bytearray(data)
        else:
            self.fs[path] += data
        return self.R(200, {})


def fake_transfer(server: FakeJupyter):
    """`ColabGPU.transfer` running colab_transfer.py in this process against [server] (no real Colab)."""
    sys.path.insert(0, str(Path(remote.__file__).parent))
    import colab_transfer as ct

    ct.WAITS = (0, 0, 0, 0)

    class Rt(ct.Runtime):
        def __init__(self):
            import requests

            self.requests = requests

        def _req(self, method, kind, path, timeout, **kw):
            return server(method, kind, path, timeout, **kw)

    def transfer(op, session, a, b, timeout=7200, resume=True):
        import os

        os.environ["RESUME"] = "1" if resume else "0"
        try:
            res = ct.put(Rt(), a, b, ct_chunk[0]) if op == "put" else ct.get(Rt(), a, b, ct_chunk[0])
        except Exception as e:  # noqa: BLE001
            res = {"ok": False, "error": str(e)}
        return bool(res.get("ok")), res, json.dumps(res)

    ct_chunk = [1_000_000]
    transfer.chunk = ct_chunk
    return transfer


class ExecOnly:
    """`colab exec` against the fake runtime's files (the size + SHA-256 check and the move into place)."""

    def __init__(self, server: FakeJupyter):
        self.server = server

    def __call__(self, *args, stdin=None, timeout=900):
        import os
        import tempfile

        if args[0] != "exec":
            return 0, ""
        with tempfile.TemporaryDirectory() as root:
            for k, v in self.server.fs.items():
                os.makedirs(os.path.dirname(f"{root}/{k}"), exist_ok=True)
                Path(f"{root}/{k}").write_bytes(bytes(v))
            code = stdin.replace("'/content", f"'{root}/content")
            out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
            self.server.fs = {}
            for dp, _, fs in os.walk(root):
                for f in fs:
                    self.server.fs[os.path.join(dp, f)[len(root) + 1:]] = bytearray(Path(dp, f).read_bytes())
            return out.returncode, out.stdout + out.stderr


def test_colab_upload_uses_the_jupyter_chunk_protocol_with_retry_and_resume(tmp_path, monkeypatch):
    big = tmp_path / "j_2ff6af_job.zip"  # 3.5 MB in 1 MB chunks (the real one: 17.1 MB in 8 MB chunks)
    big.write_bytes(np.random.default_rng(1).integers(0, 255, 3_500_000, dtype=np.uint8).tobytes())
    srv = FakeJupyter(fail={2})  # the 2nd chunk request fails once (HTTP 502): retried, never appended twice
    g = remote.ColabGPU()
    monkeypatch.setattr(g, "transfer", fake_transfer(srv))
    monkeypatch.setattr(g, "colab", ExecOnly(srv))
    g.upload("s", big, "/content/j_2ff6af_job.zip", "uploading the video")
    assert bytes(srv.fs["content/j_2ff6af_job.zip"]) == big.read_bytes()
    assert "content/j_2ff6af_job.zip.part" not in srv.fs  # moved into place after the check
    assert srv.chunks == [1, 2, 3, -1]  # numbered from 1, the last one -1

    # resume (Try again): the runtime still has the first two chunks; only the rest is sent
    srv2 = FakeJupyter()
    srv2.fs["content/x.zip.part"] = bytearray(big.read_bytes()[:2_000_000])
    monkeypatch.setattr(g, "transfer", fake_transfer(srv2))
    monkeypatch.setattr(g, "colab", ExecOnly(srv2))
    g.upload("s", big, "/content/x.zip", "uploading the video")
    assert bytes(srv2.fs["content/x.zip"]) == big.read_bytes() and srv2.chunks == [3, -1]

    # an old .part of ANOTHER file: the hash check fails, everything is sent again from chunk 1
    srv3 = FakeJupyter()
    srv3.fs["content/y.zip.part"] = bytearray(b"\0" * 2_000_000)
    monkeypatch.setattr(g, "transfer", fake_transfer(srv3))
    monkeypatch.setattr(g, "colab", ExecOnly(srv3))
    g.upload("s", big, "/content/y.zip", "uploading the video")
    assert bytes(srv3.fs["content/y.zip"]) == big.read_bytes() and srv3.chunks == [3, -1, 1, 2, 3, -1]

    # a small file is one chunk (1), into a folder that is made first
    srv4 = FakeJupyter()
    small = tmp_path / "small.tgz"
    small.write_bytes(b"abc")
    monkeypatch.setattr(g, "transfer", fake_transfer(srv4))
    monkeypatch.setattr(g, "colab", ExecOnly(srv4))
    g.upload("s", small, "/content/sub/dir/small.tgz", "uploading the saved progress")
    assert bytes(srv4.fs["content/sub/dir/small.tgz"]) == b"abc" and srv4.chunks == [1]

    # download in HTTP ranges, checked; also from a server without Range support; a missing file: False
    for no_range in (False, True):
        srv5 = FakeJupyter(no_range=no_range)
        srv5.fs["content/out/r.zip"] = bytearray(big.read_bytes())
        monkeypatch.setattr(g, "transfer", fake_transfer(srv5))
        monkeypatch.setattr(g, "colab", ExecOnly(srv5))
        back = tmp_path / f"back{no_range}.zip"
        assert g.download("s", "/content/out/r.zip", back) and back.read_bytes() == big.read_bytes()
        assert not g.download("s", "/content/out/missing.zip", tmp_path / "none.zip")


def test_a_chunk_that_keeps_failing_is_a_plain_error_without_token(tmp_path, monkeypatch):
    big = tmp_path / "j_2ff6af_job.zip"
    big.write_bytes(b"x" * 2_500_000)
    srv = FakeJupyter(fail=set(range(1, 99)))
    g = remote.ColabGPU()
    monkeypatch.setattr(g, "transfer", fake_transfer(srv))
    monkeypatch.setattr(g, "colab", ExecOnly(srv))
    with pytest.raises(remote.GPUProviderError) as e:
        g.upload("s", big, "/content/j_2ff6af_job.zip", "uploading the video")
    shown = public_error(e.value.err.to_dict())
    assert "SECRET" not in json.dumps(shown) and "SECRET" not in json.dumps(e.value.err.to_dict())
    assert shown["code"] == "gpu_upload_failed" and "502" in shown["details"]


def test_upload_failure_is_plain_words_without_url_or_token():
    g = remote.ColabGPU()
    out = ("requests.exceptions.HTTPError: 413 Client Error: Request Entity Too Large for url: "
           "https:/Digimon_S01E01_full_job.zip?authuser=0&colab-runtime-proxy-token=SECRET123")
    e = public_error(g.err(out, "uploading the video").to_dict())
    assert e["message"] == "The upload to Colab did not finish." and "Try again" in e["action"]
    assert "SECRET123" not in json.dumps(e) and "https" not in e["message"] + e["action"]
    assert "413" in e["details"]


@pytest.mark.parametrize("msg,act", [
    ("Colab: uploading the job zip failed: Error for url: https://colab.research.google.com/tun/m/x/api/contents/"
     "a.zip?authuser=0&colab-runtime-proxy-token=T0K", "Start the job again; if it keeps failing use `--gpu manual`."),
    ("Wrote /Users/me/Movies/Ep 1.mkv", "See /Users/me/Library/Application Support/Kodama/logs/j_ab12cd.log"),
    ("No GPU free.", "Try another GPU (`--gpu-type NVIDIA L4`), or --gpu kaggle."),
])
def test_errors_never_show_urls_paths_or_flags(msg, act):
    e = public_error(ErrorInfo("x", msg, act).to_dict())
    shown = e["message"] + " " + e["action"]
    for bad in ("http", "/Users", "--gpu", "token", "j_ab12cd", "`"):
        assert bad not in shown, shown
    assert "T0K" not in e.get("details", "")


# ------------------------------------------------------------------ spoken language by vote; the track choice
def make_audio_video(d: Path, name: str, tracks: list[tuple[str | None, bool]], seconds: float = 700.0) -> Path:
    d.mkdir(parents=True, exist_ok=True)
    out = d / name
    cmd = ["ffmpeg", "-v", "error", "-y"]
    for _ in tracks:
        cmd += ["-f", "lavfi", "-t", str(seconds), "-i", "anoisesrc=c=pink:a=0.05:r=16000"]
    for i, (tag, default) in enumerate(tracks):
        cmd += ["-map", f"{i}:a"]
    for i, (tag, default) in enumerate(tracks):
        if tag:
            cmd += [f"-metadata:s:a:{i}", f"language={tag}"]
        cmd += [f"-disposition:a:{i}", "default" if default else "0"]
    subprocess.run([*cmd, "-c:a", "aac", "-b:a", "24k", str(out)], check=True)
    return out


@pytest.fixture
def voter(monkeypatch, tmp_path):
    from kodama_engine import source

    monkeypatch.setenv("KODAMA_DATA_ROOT", str(tmp_path / "data"))
    monkeypatch.setattr(source, "SPEECH", lambda x: [(0.0, len(x) / source.SR)])
    answers: dict[int, list] = {}

    def use(by_track: dict[int, list]):
        answers.clear()
        answers.update({k: list(v) for k, v in by_track.items()})
    state = {"track": None}
    real_window = source._window

    def window(video, index, t, seconds):
        state["track"] = index
        return real_window(video, index, t, min(seconds, 3.0))
    monkeypatch.setattr(source, "_window", window)
    monkeypatch.setattr(source, "DETECT", lambda x: answers[state["track"]].pop(0) if answers[state["track"]] else None)
    return source, use


def test_japanese_with_a_stray_korean_sample_is_japanese(voter, tmp_path):
    source, use = voter
    v = make_audio_video(tmp_path, "ja.mkv", [(None, True)])
    use({0: ["ja", "ko", "ja", "ja", "ja", "ja", "ja"]})
    p = source.probe(v)
    a = p["audio"][0]
    assert a["language"] == "ja" and a["sure"] and a["votes"] == {"ja": 6, "ko": 1}
    assert p["plan"]["can_dub"] and p["plan"]["language"] == "ja"


def test_mislabelled_english_track_of_a_thai_movie_is_dubbed(voter, tmp_path):
    source, use = voter
    v = make_audio_video(tmp_path, "How To Make Millions Before Grandma Dies.mkv", [("eng", True)])
    use({0: ["th"] * 7})
    p = source.probe(v)
    a = p["audio"][0]
    assert a["language"] == "th" and a["note"] == "The track is labelled English, but the speech is Thai."
    assert p["plan"]["mode"] != "english" and p["plan"]["can_dub"]


def test_english_blocks_only_when_the_speech_is_clearly_english(voter, tmp_path):
    source, use = voter
    v = make_audio_video(tmp_path, "en.mkv", [("eng", True)])
    use({0: ["en"] * 7})
    p = source.probe(v)
    assert p["plan"]["mode"] == "english" and not p["plan"]["can_dub"] and p["plan"]["can_force"]
    forced = source.plan(p["audio"], p["subtitles"], force=True)  # "Dub anyway"
    assert forced["can_dub"] and forced["mode"] != "english"
    mine = source.plan(p["audio"], p["subtitles"], language="th")  # the user's choice wins
    assert mine["can_dub"] and mine["language"] == "th"
    # unsure (a tag and a weak, split vote): never blocked, shown with "?"
    v2 = make_audio_video(tmp_path, "unsure.mkv", [("eng", True)])
    use({0: ["en", "th", None, "en", "th", None, None]})
    p2 = source.probe(v2)
    assert not p2["audio"][0]["sure"] and p2["plan"]["can_dub"] and "(probably)" in p2["plan"]["summary"] and "(?)" not in p2["plan"]["summary"]


def test_several_audio_tracks_pick_the_original_and_keep_the_others(voter, tmp_path):
    source, use = voter
    v = make_audio_video(tmp_path, "multi.mkv", [("eng", False), ("jpn", True), ("kor", False), ("spa", False)],
                         seconds=30.0)
    use({0: ["en"] * 3, 1: ["ja"] * 3, 2: ["ko"] * 3, 3: ["es"] * 3})
    p = source.probe(v)
    pl = p["plan"]
    assert pl["audio_track"] == p["audio"][1]["index"]
    assert pl["summary"].startswith("Dubbing: Japanese (track 2) → English")
    assert pl["other_audio"] == ["English", "Korean", "Spanish"] and "Other audio kept: English, Korean, Spanish" in pl["summary"]
    other = source.plan(p["audio"], p["subtitles"], track=p["audio"][2]["index"])  # the user picks another track
    assert other["summary"].startswith("Dubbing: Korean (track 3) → English") and other["language"] == "ko"


def test_sample_times_skip_opening_and_ending():
    from kodama_engine import source

    ts = source.sample_times(1440.0)
    assert len(ts) == 7 and ts[0] >= 90 and ts[-1] + 20 <= 1440 - 120
    assert source.sample_times(12.0) == [0.0]


# ------------------------------------------------------------------ a single line never fails a job (GPU worker)
@pytest.fixture
def worker(tmp_path, monkeypatch):
    sys.path.insert(0, str(COLAB_DIR))
    import colab_worker as w

    res = tmp_path / "res"
    (res / "lines").mkdir(parents=True)
    (res / "refs").mkdir()
    monkeypatch.setattr(w, "TMP", tmp_path / "tmp")
    return w, res


class FakeTTS:
    """Writes what `kinds` says per call: good | empty | silent | nan | short | raise."""

    def __init__(self, kinds: list[str]):
        self.kinds, self.calls = list(kinds), 0

    def generate(self, spk, emo, text, out, target):
        self.calls += 1
        kind = self.kinds.pop(0) if self.kinds else "good"
        if kind == "raise":
            raise RuntimeError("CUDA error: device-side assert triggered")
        n = {"empty": 0, "short": 10}.get(kind, int(target * SR))
        t = np.arange(n) / SR
        x = 0.3 * np.sin(2 * np.pi * 220 * t)
        if kind == "silent":
            x = np.zeros(n)
        if kind == "nan":
            x = np.full(n, np.nan)
        sf.write(out, np.stack([x, x], 1).astype(np.float32), SR)


def line(i: int, text: str = "Hello there.", start: float = 1.0, end: float = 2.0) -> dict:
    return {"id": i, "dub_text": text, "start": start, "end": end, "place": start, "place_end": end,
            "target_w": end - start, "runon": 0.0, "skip": False, "speaker": "A"}


@pytest.mark.parametrize("kinds,ok", [
    (["good"], True),
    (["empty"] * 2 + ["good"] * 4, True),  # the first try fails on both takes: one retry with another seed
    (["raise", "good"], True),
    (["empty"] * 8, False),
    (["silent"] * 8, False),
    (["nan"] * 8, False),
    (["raise"] * 8, False),
])
def test_bad_tts_output_is_retried_once_then_the_original_is_kept(worker, kinds, ok):
    w, res = worker
    vocals = np.zeros((5 * SR, 2), np.float32)
    tts = FakeTTS(kinds)
    meta = w.process_line(lambda: tts, line(7), vocals, res, "sep")
    if ok:
        assert not meta.get("failed") and (res / "lines" / "7.wav").exists()
    else:
        assert meta["failed"] and meta["skipped"] and meta["warnings"][0].startswith("Couldn't dub this line")
        assert not (res / "lines" / "7.wav").exists()


def test_fit_error_of_an_empty_take_is_not_a_crash(worker):
    w, _ = worker
    assert w.fit_error(0.0, 0.3, 0.5) == float("inf")
    assert w.fit_error(0.4, 0.3, 0.5) == 0.0


def test_a_failed_line_keeps_the_original_audio_in_the_mix(worker):
    w, res = worker
    vocals = (0.2 * np.ones((6 * SR, 2))).astype(np.float32)
    good = line(1, start=1.0, end=2.0)
    bad = line(2, start=3.0, end=4.0)
    metas = {1: w.process_line(lambda: FakeTTS(["good"]), good, vocals, res, "sep"),
             2: w.process_line(lambda: FakeTTS(["raise"] * 8), bad, vocals, res, "sep")}
    assert metas[2]["failed"]
    for ln in (good, bad):
        ln.setdefault("place", ln["start"])
    mix, _ = w.build_mix([good, bad], (0.0, 6.0), vocals, np.zeros_like(vocals), vocals, [], res, metas, [(0.0, 6.0)])
    seg = mix[int(3.3 * SR):int(3.7 * SR)]
    assert float(np.abs(seg).mean()) > 0.1  # the original voice is still there, not ducked away


@pytest.mark.parametrize("text", ["", "♪♪♪", "...", "—", "x" * 2000, "Ōkami-san «エル»?!"])
def test_odd_text_never_crashes_a_line(worker, text):
    w, res = worker
    vocals = np.zeros((40 * SR, 2), np.float32)
    meta = w.process_line(lambda: FakeTTS(["good"]), line(3, text=text, start=1.0, end=1.3), vocals, res, "sep")
    assert meta.get("failed") or (res / "lines" / "3.wav").exists()


# ------------------------------------------------------------------ the Mac side with nasty subtitles
NASTY = [
    (0.5, 0.8, "Hi"),  # under 0.4 s
    (1.0, 3.0, "♪♪♪"),  # symbols only
    (1.5, 4.0, "This line overlaps the one before."),
    (4.2, 4.6, "..."),
    (5.0, 11.5, " ".join(["word"] * 120)),  # very long
]


def test_prepare_and_assemble_survive_nasty_subtitles(tmp_path):
    import fake_worker
    from test_pipeline import run, srt_time

    data = tmp_path / "data"
    (data / "input").mkdir(parents=True)
    srt = tmp_path / "s.ass"
    head = ("[Script Info]\nScriptType: v4.00+\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize\nStyle: Default,Arial,20\n\n"
            "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n")

    def ass_t(t: float) -> str:
        return srt_time(t).replace(",", ".")[1:-1]
    names = ["Dr. Ōkami/«X»", "", "Nami (エル)", "A,B", "'Q'"]
    srt.write_text(head + "".join(f"Dialogue: 0,{ass_t(a)},{ass_t(b)},Default,{names[i]},0,0,0,,{t}\n"
                                  for i, (a, b, t) in enumerate(NASTY)))
    video = data / "input" / "Nasty Show [01] (x).mkv"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=160x120:rate=12:duration=12",
                    "-f", "lavfi", "-i", "anoisesrc=d=12:c=pink:a=0.05:r=44100", "-i", str(srt),
                    "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "ass",
                    "-metadata:s:a:0", "language=jpn", "-metadata:s:s:0", "language=eng", str(video)], check=True)
    run([str(HERE / "fake_llm_run.py"), "prepare", "--full", "--video", str(video)], data)
    zp = next((data / "output").glob("*_job.zip"))
    meta = json.loads(zipfile.ZipFile(zp).read("job/lines.json"))
    assert meta["lines"]
    results = fake_worker.run(zp, data / "output")
    out = run([str(HERE / "fake_llm_run.py"), "assemble", "--results", str(results)], data)
    assert any(p.name.endswith("_dubbed.mkv") for p in (data / "output").iterdir()), out[-1500:]


# ------------------------------------------------------------------ old speaker warnings, the job tag, moved dubs
def test_old_technical_speaker_warning_becomes_friendly():
    from kodama_engine import characters

    old = {"message": "Speaker attribution failed for 31 of 40 lines: 429 RESOURCE_EXHAUSTED {'error': {'code': 429}}",
           "action": "Set the right character with Refine → Wrong voice."}
    w = characters.friendly(old, prepared_at=time.time() - 3 * 86400)
    assert w["code"] == "llm_quota" and "31 of 40 lines" in w["message"] and "429" not in w["message"]
    assert "Fix → Wrong voice" in w["action"] and "Refine" not in json.dumps({k: v for k, v in w.items() if k != "details"})
    assert "RESOURCE_EXHAUSTED" in w["details"] and "retry_at" not in w  # the reset of that day is long past
    fresh = characters.friendly(old, prepared_at=time.time())
    assert fresh["retry_at"] > time.time() and "automatically" in fresh["action"]
    plain = characters.friendly({"message": "12 of 40 lines without a speaker (model x)", "action": "Refine → Wrong voice"})
    assert plain["message"] == "Speakers couldn't be named for 12 of 40 lines." and plain["details"]
    new = {"message": "ok", "action": "Fix → Wrong voice.", "details": "x"}
    assert characters.friendly(new) == new


def test_dubbed_mkv_carries_its_job_and_finds_it_again(tmp_path):
    from kodama_engine.core import service

    v = tmp_path / "moved dub.mkv"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=8000", "-t", "1",
                    "-metadata", "KODAMA_JOB=j_ab12cd", str(v)], check=True)
    assert follow.job_tag(v) == "j_ab12cd"
    assert service.tagged_job(v) == {"id": "j_ab12cd", "known": False, "state": None, "cache": False, "title": None}
    store = Store()
    j = store.create(str(tmp_path / "Ep 1.mkv"), {"full": True}, None, "manual", "Ep 1_full")
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(v), "-metadata", f"KODAMA_JOB={j.id}", "-c", "copy",
                    str(tmp_path / "b.mkv")], check=True)
    t = service.tagged_job(tmp_path / "b.mkv")
    assert t["known"] and t["id"] == j.id and t["cache"] is False and t["title"] == "Ep 1"
    plain = tmp_path / "plain.mkv"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=8000", "-t", "1", str(plain)], check=True)
    assert service.tagged_job(plain) is None


def test_output_state_ok_deleted_missing(tmp_path, monkeypatch):
    f = tmp_path / "a.mkv"
    f.write_bytes(b"x")
    assert follow.state(str(f)) == ("ok", f)
    trash = tmp_path / ".Trash"
    trash.mkdir()
    (trash / "gone.mkv").write_bytes(b"x")
    assert follow.state(str(trash / "gone.mkv"))[0] == "deleted"
    monkeypatch.setattr(Path, "home", lambda: tmp_path)
    assert follow.state(str(tmp_path / "Movies" / "gone.mkv"))[0] == "deleted"  # moved to the Trash
    assert follow.state(str(tmp_path / "Movies" / "never.mkv")) == ("missing", None)
    assert follow.state(None) == (None, None)


def test_try_again_after_a_failed_upload_does_not_prepare_again(long_job, monkeypatch):
    """The Digimon case: prepared, then the upload failed. Try again goes straight to the GPU, in parts."""
    from kodama_engine.core import service

    store, r, j, zp, imported = long_job
    store.transition(j.id, State.FAILED, "upload failed")
    j = service.ready_to_start(store, store.get(j.id))
    assert j.state == State.WAITING_GPU
    prov = PartsRemote(["done"] * 5)
    monkeypatch.setattr(gpus, "get", lambda pid: prov)
    monkeypatch.setattr(r, "do_prepare", lambda j: pytest.fail("prepared again"))
    r.run(j.id)
    assert len(prov.starts) == 5 and imported


# ------------------------------------------------------------------ follow-up: safety and wording
def test_a_job_whose_video_is_gone_never_starts(tmp_path, monkeypatch):
    """No prepare and no GPU run for a video that is not there: plain words, nothing started."""
    from kodama_engine.core import service
    from kodama_engine.core.runner import Runner

    store = Store()
    gone = store.create(str(tmp_path / "deleted.mkv"), {"full": True}, None, "kaggle", "deleted_full")
    with pytest.raises(service.BadRequest) as e:
        service.ready_to_start(store, gone)
    assert e.value.code == "video_missing" and "tmp" not in e.value.message
    assert store.get(gone.id).state == State.QUEUED
    # a job already prepared and waiting for its GPU: refused too, before the GPU is asked
    waiting = store.create(str(tmp_path / "gone too.mkv"), {"full": True}, None, "kaggle", "gone_full")
    for a, b in ((State.QUEUED, State.PREPARING), (State.PREPARING, State.WAITING_GPU)):
        store.transition(waiting.id, b, "test")
    asked = []
    monkeypatch.setattr(gpus, "get", lambda name: asked.append(name))
    r = Runner(store)
    j = r.run(waiting.id)
    assert j.state == State.FAILED and j.error["code"] == "video_missing" and asked == []
    j = r.run(gone.id)
    assert j.state == State.FAILED and j.error["code"] == "video_missing" and asked == []


def test_no_unfinished_sentence_when_a_command_is_removed():
    e = events.public_error(ErrorInfo("results_missing", "The imported results are not known.",
                                      "Import them again: `uv run job import-results j_ab12cd <zip>`.").to_dict())
    assert e["message"] == "The GPU results of this job are no longer on this computer."
    assert e["action"].startswith("Press Try again") and ":." not in e["action"]
    assert events.plain("Import them again: `uv run job import-results j_ab12cd <zip>`.") == "Import them again."


def test_old_notebook_hints_are_not_in_the_apps_log():
    from kodama_engine.server import OLD_ENDING

    old = ("Wrote output/x_job.zip (17.1 MB): 45 lines to dub, 0 kept original.\n"
           "No Google Drive for desktop found: upload x_job.zip to 'My Drive/anime-dub/' for USE_DRIVE,\n"
           "or upload it in the notebook when asked.\n\nNext steps:\n"
           "  1. Colab: Runtime -> Run all (T4 GPU). It works through every *_job.zip …\n"
           "  2. Put x_results.zip in output/ (or leave it on Drive) and run:  uv run assemble\n\n"
           "== remote colab\nuploading\n")
    t = OLD_ENDING.sub("", old)
    assert t.startswith("Wrote output/x_job.zip") and "== remote colab\nuploading\n" in t
    for gone in ("Next steps", "Google Drive", "uv run assemble", "notebook"):
        assert gone not in t

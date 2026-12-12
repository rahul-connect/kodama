"""M7b: speech-to-text backend by platform, and the first-run ffmpeg download (no network, no models)."""
from __future__ import annotations

import hashlib
import json
import sys
import types
import zipfile
from pathlib import Path

import numpy as np
import pytest

from kodama_engine import runtime_setup, stt


@pytest.mark.parametrize("plat,machine,want", [
    ("darwin", "arm64", "mlx"), ("darwin", "x86_64", "faster"), ("win32", "AMD64", "faster"), ("linux", "x86_64", "faster"),
])
def test_the_backend_is_picked_by_platform(monkeypatch, plat, machine, want):
    monkeypatch.delenv("KODAMA_STT", raising=False)
    monkeypatch.setattr(stt.sys, "platform", plat)
    monkeypatch.setattr(stt.platform, "machine", lambda: machine)
    assert stt.backend() == want
    monkeypatch.setenv("KODAMA_STT", "faster" if want == "mlx" else "mlx")
    assert stt.backend() != want


def test_faster_whisper_gives_the_mlx_results_format(monkeypatch):
    calls = {}

    class Word:
        def __init__(self, w, a, b):
            self.word, self.start, self.end, self.probability = w, a, b, 0.9

    class Seg:
        def __init__(self, a, b, text, words):
            self.start, self.end, self.text, self.words = a, b, text, words

    class Model:
        def __init__(self, name, **kw):
            calls["model"] = (name, kw["device"], kw["compute_type"])

        def transcribe(self, x, **kw):
            calls["kw"] = kw
            return iter([Seg(0.0, 1.2, " Hello there.", [Word(" Hello", 0.0, 0.5), Word(" there.", 0.5, 1.2)])]), \
                types.SimpleNamespace(language="en")

        def detect_language(self, x):
            return "ja", 0.8, [("ja", 0.8), ("en", 0.2)]

    monkeypatch.setitem(sys.modules, "faster_whisper", types.SimpleNamespace(WhisperModel=Model))
    monkeypatch.setenv("KODAMA_STT", "faster")
    stt._faster_model.cache_clear()
    r = stt.transcribe(np.zeros(16000, np.float32), "en", word_timestamps=True, initial_prompt="Names: Ippo.")
    assert calls["model"] == ("large-v3-turbo", "cpu", "int8")
    assert calls["kw"]["language"] == "en" and calls["kw"]["word_timestamps"] and not calls["kw"]["condition_on_previous_text"]
    assert r == {"text": " Hello there.", "language": "en", "segments": [{
        "start": 0.0, "end": 1.2, "text": " Hello there.",
        "words": [{"word": " Hello", "start": 0.0, "end": 0.5, "probability": 0.9},
                  {"word": " there.", "start": 0.5, "end": 1.2, "probability": 0.9}]}]}
    assert stt.language_probs(np.zeros(16000, np.float32)) == {"ja": 0.8, "en": 0.2}
    # the evaluator and the transcription use the same backend
    from kodama_engine import evalaudio, source
    assert evalaudio.transcribe_words(np.zeros(16000, np.float32)) == [
        {"word": "Hello", "start": 0.0, "end": 0.5}, {"word": "there.", "start": 0.5, "end": 1.2}]
    assert source.whisper_segments(np.zeros(16000, np.float32), "ja") == [{"start": 0.0, "end": 1.2, "text": "Hello there."}]
    stt._faster_model.cache_clear()


def test_mlx_repo_names_map_to_faster_whisper_models():
    assert stt.faster_name("mlx-community/whisper-large-v3-turbo") == "large-v3-turbo"
    assert stt.faster_name("mlx-community/whisper-small-mlx") == "small"
    assert stt.faster_name("medium") == "medium"


def _zip(path: Path, names: dict[str, bytes]) -> str:
    with zipfile.ZipFile(path, "w") as z:
        for n, b in names.items():
            z.writestr(n, b)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _gz(path: Path, data: bytes) -> str:
    import gzip
    with gzip.open(path, "wb") as f:
        f.write(data)
    return hashlib.sha256(path.read_bytes()).hexdigest()


@pytest.fixture
def quick(monkeypatch):
    """No pauses between tries; fake binaries count as working unless a test says otherwise."""
    monkeypatch.setattr(runtime_setup, "PAUSE_S", 0)
    monkeypatch.setattr(runtime_setup, "works", lambda ff, fp: "")
    monkeypatch.setattr(runtime_setup, "LOOK_IN", ())
    monkeypatch.setenv("PATH", "")


def _src(id_: str, *files: tuple[str, str, str]) -> runtime_setup.Source:
    return runtime_setup.Source(id_, id_, tuple(runtime_setup.File(u, h, b) for u, h, b in files))


def test_ffmpeg_is_downloaded_checked_and_kept(tmp_path, monkeypatch, capsys, quick):
    a, p = tmp_path / "ffmpeg-darwin-arm64.gz", tmp_path / "ffprobe-darwin-arm64.gz"
    sha_a, sha_p = _gz(a, b"#!bin ffmpeg"), _gz(p, b"#!bin ffprobe")
    b = tmp_path / "win.zip"
    sha_b = _zip(b, {"ffmpeg-8.0/bin/ffmpeg.exe": b"MZ", "ffmpeg-8.0/bin/ffprobe.exe": b"MZ", "ffmpeg-8.0/LICENSE": b"GPL"})
    monkeypatch.setattr(runtime_setup, "SOURCES", {
        "mac-arm64": [_src("gh", (a.as_uri(), sha_a, "ffmpeg"), (p.as_uri(), sha_p, "ffprobe"))],
        "win-x64": [_src("win", (b.as_uri(), sha_b, "ffmpeg.exe"), (b.as_uri(), sha_b, "ffprobe.exe"))]})
    dest = tmp_path / "bin"
    assert runtime_setup.install_ffmpeg(dest, "mac-arm64") == "gh"
    assert (dest / "ffmpeg").read_bytes() == b"#!bin ffmpeg" and (dest / "ffmpeg").stat().st_mode & 0o100
    assert (dest / "ffmpeg.version").read_text() == "gh"
    runtime_setup.install_ffmpeg(dest, "win-x64")
    assert sorted(p.name for p in dest.iterdir() if p.suffix == ".exe") == ["ffmpeg.exe", "ffprobe.exe"]
    capsys.readouterr()
    assert runtime_setup.install_ffmpeg(dest, "win-x64") == "cached"  # same source: nothing downloaded
    assert json.loads(capsys.readouterr().out.splitlines()[-1]).get("cached") is True


def test_an_install_from_before_v1_0_1_counts_as_installed(tmp_path, quick):
    dest = tmp_path / "bin"
    dest.mkdir()
    for b in ("ffmpeg", "ffprobe"):
        (dest / b).write_bytes(b"x")
    (dest / "ffmpeg.version").write_text("9.1")
    assert runtime_setup.install_ffmpeg(dest, "mac-arm64") == "cached"


def test_a_refused_source_is_retried_then_the_next_one_is_used(tmp_path, monkeypatch, capsys, quick):
    import urllib.error
    good = tmp_path / "ffmpeg.zip"
    sha = _zip(good, {"ffmpeg": b"f", "ffprobe": b"p"})
    asked: list[str] = []
    real = runtime_setup._download

    def download(url, dest, step):
        asked.append(url)
        if "refused.example" in url:
            raise urllib.error.HTTPError(url, 403, "Forbidden", {}, None)
        real(url, dest, step)

    monkeypatch.setattr(runtime_setup, "_download", download)
    monkeypatch.setattr(runtime_setup, "SOURCES", {"mac-arm64": [
        _src("first", ("https://refused.example/ffmpeg.zip", "0" * 64, "ffmpeg")),
        _src("second", (good.as_uri(), sha, "ffmpeg"), (good.as_uri(), sha, "ffprobe"))]})
    assert runtime_setup.install_ffmpeg(tmp_path / "bin", "mac-arm64") == "second"
    assert asked.count("https://refused.example/ffmpeg.zip") == 3  # three tries
    notice = next(json.loads(ln) for ln in capsys.readouterr().out.splitlines() if "notice" in ln)
    assert notice["notice"] == "Couldn't download ffmpeg (the server refused). Kodama will try another source."
    assert "403" in notice["details"]


def test_a_wrong_checksum_or_a_build_without_the_needed_encoders_is_skipped(tmp_path, monkeypatch, capsys, quick):
    a = tmp_path / "ffmpeg.zip"
    sha = _zip(a, {"ffmpeg": b"x", "ffprobe": b"y"})
    monkeypatch.setattr(runtime_setup, "works", lambda ff, fp: "has no libx264")
    monkeypatch.setattr(runtime_setup, "SOURCES", {runtime_setup.platform_key(): [
        _src("damaged", (a.as_uri(), "0" * 64, "ffmpeg")),
        _src("incomplete", (a.as_uri(), sha, "ffmpeg"), (a.as_uri(), sha, "ffprobe"))]})
    monkeypatch.setattr(runtime_setup, "_exe", lambda key: "")
    assert runtime_setup.main(["ffmpeg", str(tmp_path / "bin")]) == 1
    lines = [json.loads(ln) for ln in capsys.readouterr().out.splitlines()]
    notices = [ln["notice"] for ln in lines if "notice" in ln]
    assert notices == ["Couldn't download ffmpeg (the download was damaged). Kodama will try another source.",
                       "Couldn't download ffmpeg (this build is missing a video tool Kodama needs)."]
    last = lines[-1]
    assert last["ok"] is False and "Try again" in last["message"] and "HTTP" not in last["message"]
    assert "SHA-256" in last["details"] and "libx264" in last["details"]
    assert not (tmp_path / "bin" / "ffmpeg").exists()


def test_a_working_ffmpeg_on_this_computer_is_used_without_a_download(tmp_path, monkeypatch, capsys, quick):
    brew = tmp_path / "homebrew" / "bin"
    brew.mkdir(parents=True)
    for b in ("ffmpeg", "ffprobe"):
        (brew / b).write_text("#!/bin/sh\n")
    monkeypatch.setattr(runtime_setup, "LOOK_IN", (str(brew),))
    monkeypatch.setattr(runtime_setup, "SOURCES", {"mac-arm64": [_src("never", ("https://x.invalid/f.zip", "0", "f"))]})
    dest = tmp_path / "bin"
    assert runtime_setup.install_ffmpeg(dest, "mac-arm64") == f"system:{brew.resolve()}"
    assert (dest / "ffmpeg").is_symlink() and (dest / "ffmpeg").resolve() == (brew / "ffmpeg").resolve()
    assert runtime_setup.install_ffmpeg(dest, "mac-arm64") == "cached"
    (brew / "ffmpeg").unlink()  # Homebrew's ffmpeg removed later: the link is broken, so it is not installed
    assert not runtime_setup._installed(dest, "mac-arm64")


@pytest.mark.skipif(sys.platform == "win32", reason="shell scripts stand in for ffmpeg")
def test_works_reads_the_encoder_list(tmp_path):
    full = "\n".join(f" A....D {e:<20} x" for e in runtime_setup.NEEDED_ENCODERS)
    ff, fp = tmp_path / "ffmpeg", tmp_path / "ffprobe"
    ff.write_text(f"#!/bin/sh\ncat <<'E'\nEncoders:\n V..... = Video\n ------\n{full}\nE\n")
    fp.write_text("#!/bin/sh\necho ffprobe version 9\n")
    for f in (ff, fp):
        f.chmod(0o755)
    assert runtime_setup.works(ff, fp) == ""
    ff.write_text("#!/bin/sh\necho ' A....D aac   AAC'\n")
    assert runtime_setup.works(ff, fp) == "has no flac, libx264, ass, subrip, mov_text"
    assert runtime_setup.works(tmp_path / "nope", fp).startswith("does not run")


def test_downloads_send_kodamas_user_agent(tmp_path):
    """The macOS builder's server answers Python's default User-Agent with 403 Forbidden (the v1.0.0 bug)."""
    import http.server
    import threading

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            ok = not self.headers.get("User-Agent", "").startswith("Python-urllib")
            self.send_response(200 if ok else 403)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")

        def log_message(self, *a):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        runtime_setup.fetch(f"http://127.0.0.1:{srv.server_port}/ffmpeg.zip", tmp_path / "f.zip", "ffmpeg", pause_s=0)
        assert (tmp_path / "f.zip").read_bytes() == b"ok"
    finally:
        srv.shutdown()


def test_every_pinned_source_has_two_programs_and_a_real_checksum():
    for key, sources in runtime_setup.SOURCES.items():
        assert len(sources) >= 2, key  # a second source as fallback
        for s in sources:
            assert sorted(f.binary.removesuffix(".exe") for f in s.files) == ["ffmpeg", "ffprobe"], (key, s.id)
            assert all(f.url.startswith("https://") and len(f.sha256) == 64 for f in s.files), (key, s.id)


# ------------------------------------------------------------------ v1.0.3: the Colab plan and Kodama's own usage
def test_the_colab_plan_sets_the_monthly_units_and_usage_counts_kodamas_own(tmp_path, monkeypatch):
    monkeypatch.setenv("KODAMA_HOME", str(tmp_path))
    from kodama_engine.core import colab_share
    from kodama_engine.core.usage import Meter
    m = Meter()
    m.record("gpu_units", "colab", 1.25)
    assert m.usage("colab")["limit"] == 100  # not chosen yet: limits.json, as before
    colab_share.save_settings({"colab_plan": "free"})
    u = m.usage("colab")
    assert u == {"used": 1.25, "unit": "compute units", "per": "month", "limit": None}
    assert m.gpu_left("colab") is None and m.quota_text("colab") == "1.2 compute units used this month"
    colab_share.save_settings({"colab_plan": "pro_plus"})
    assert m.usage("colab")["limit"] == 500 and m.gpu_left("colab") == 498.75
    assert m.usage("manual")["limit"] == 500  # the notebook uses the same Colab units
    assert m.usage("kaggle") == {"used": 0.0, "unit": "hours", "per": "week", "limit": 30}
    with pytest.raises(ValueError):
        colab_share.save_settings({"colab_plan": "enterprise"})
    m.close()

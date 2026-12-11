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


def test_ffmpeg_is_downloaded_checked_and_kept(tmp_path, monkeypatch, capsys):
    a = tmp_path / "ffmpeg.zip"
    sha_a = _zip(a, {"ffmpeg": b"#!bin ffmpeg"})
    b = tmp_path / "win.zip"
    sha_b = _zip(b, {"ffmpeg-8.0/bin/ffmpeg.exe": b"MZ", "ffmpeg-8.0/bin/ffprobe.exe": b"MZ", "ffmpeg-8.0/LICENSE": b"GPL"})
    monkeypatch.setattr(runtime_setup, "FFMPEG", {"mac-arm64": [(a.as_uri(), sha_a, ("ffmpeg",))],
                                                  "win-x64": [(b.as_uri(), sha_b, ("ffmpeg.exe", "ffprobe.exe"))]})
    dest = tmp_path / "bin"
    runtime_setup.install_ffmpeg(dest, "mac-arm64")
    assert (dest / "ffmpeg").read_bytes() == b"#!bin ffmpeg" and (dest / "ffmpeg").stat().st_mode & 0o100
    runtime_setup.install_ffmpeg(dest, "win-x64")
    assert sorted(p.name for p in dest.iterdir() if p.suffix == ".exe") == ["ffmpeg.exe", "ffprobe.exe"]
    capsys.readouterr()
    runtime_setup.install_ffmpeg(dest, "win-x64")  # same version: nothing downloaded
    assert json.loads(capsys.readouterr().out.splitlines()[-1]).get("cached") is True


def test_a_wrong_checksum_is_refused_in_plain_words(tmp_path, monkeypatch, capsys):
    a = tmp_path / "ffmpeg.zip"
    _zip(a, {"ffmpeg": b"x"})
    monkeypatch.setattr(runtime_setup, "FFMPEG", {runtime_setup.platform_key(): [(a.as_uri(), "0" * 64, ("ffmpeg",))]})
    assert runtime_setup.main(["ffmpeg", str(tmp_path / "bin")]) == 1
    last = json.loads(capsys.readouterr().out.splitlines()[-1])
    assert last["ok"] is False and "checksum" in last["message"] and "Try again" in last["message"]
    assert not (tmp_path / "bin" / "ffmpeg").exists()

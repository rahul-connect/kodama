"""Colab GPU worker: vocal separation + IndexTTS2 voice-cloned English lines + mix.

Run inside the index-tts virtualenv (it has torch + indextts):
    cd /content/index-tts && PYTHONPATH=. .venv/bin/python /content/job/colab_worker.py --job /content/job

Duration control: IndexTTS2's public infer() has NO duration target yet (README:
"not yet enabled in this release"; only IndexTTS-2.5 has duration_factor). So we
generate naturally, trim silence, then time-stretch with ffmpeg atempo within
[0.85, 1.20]; if still too long we let it run into the following gap but never into
the next dubbed line (short fade-out as last resort). `max_mel_tokens` is only used
as a safety cap against runaway generations.

Placement & length: each English line starts where the Japanese voice starts (Silero
VAD on the separated vocals) and is sized to the Japanese voiced span, stretched
within 0.85-1.10x to end within +-100 ms of it (or up to
+150 ms later when the next line isn't right after); lines are only ever shortened at a pause; lines still >15% off are listed in
report.json "needs_rewrite".

Voice bank: lines are grouped by speaker (WeSpeaker embeddings + clustering); each
speaker gets one clean 6-10 s timbre reference (spk_audio_prompt) built from their
clearest non-shouted lines; each line's own clip stays the emotion prompt.

Names: names not yet verified for the series are checked with Whisper in the
generated audio; misheard ones get rule-based respellings (no hyphens) until heard.

Dual-speaker subtitles arrive pre-split (proportional timing); here the split point
is moved to the most plausible pause found by an energy VAD on the separated vocals.

Mix: original vocals are kept everywhere no dubbed English line plays (crowd,
breaths, grunts, skipped lines), with short crossfades around each dubbed line.

Resumable: separation runs in ~3-minute pieces, dubbing in ~3-minute chunks in time
order; every piece, line and chunk is saved as soon as it is finished, and a re-run
continues after the last one. Point --results at Google Drive to survive a VM reset.
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from difflib import SequenceMatcher
from pathlib import Path

import numpy as np
import soundfile as sf

SR = 44100
TEMPO_MIN, TEMPO_MAX = 0.85, 1.10
RUNON_S = 0.15  # English may run on this far past the Japanese end if the next line isn't right after
END_TOL_S = 0.10  # aim: English ends within +-100 ms of the Japanese voice end
REWRITE_TOL = 0.15  # still >15% off after stretching -> report as needs_rewrite
MIN_WPS, MAX_WPS = 2.0, 3.2  # same word budget as prepare (for rewrite suggestions)
REF_PAD = 0.10
SHORT_REF_S = 1.5
GAP_TO_NEXT = 0.05  # seconds kept free before the next dubbed line
MAX_ROOM_S = 1.5  # a "cut off" fix may run on this far into free time after the Japanese end
TAKE_KEYS = ("take_seed", "emo_ref_line", "emo_wide", "room_s", "force_bank")  # per-line fixes from the app (absent = default)
FADE_S = 0.08
XFADE_S = 0.04  # crossfade between original vocals and a dubbed line
DUCK_PAD_S = 0.05  # original vocals muted this much around each dubbed line's slot
BLEED_PAD_S, BLEED_GAIN = 0.15, 0.5  # Japanese heard under the dub: wider mute, background stem -6 dB in that range
BLEED_SHARE = 0.3  # the background stem holds speech in this share of a dubbed line's Japanese span -> duck_extra
TOKENS_PER_SEC = 50  # semantic codes ~50 Hz (mel frames = codes * 1.72 at 22050/256)
# M7d: the device of this run ($KODAMA_DEVICE: cuda on Colab/Kaggle/NVIDIA, mps on Apple silicon). The ONNX
# speaker embeddings use CUDA or the CPU only.
EMB_DEVICE = "cuda" if os.environ.get("KODAMA_DEVICE", "cuda") == "cuda" else "cpu"
_BS = "model_bs_roformer_ep_317_sdr_12.9755.ckpt"
# audio-separator ignores batch size for RoFormer models (it runs one chunk at a time),
# so precision and window overlap (model default 4) are the real speed levers.
SEP_VARIANTS: dict[str, tuple[str, list[str]]] = {
    "roformer_fp32": (_BS, []),
    "roformer_autocast": (_BS, ["--use_autocast"]),
    "roformer_fp16": (_BS, ["--use_native_fp16"]),
    "roformer_fp16_overlap2": (_BS, ["--use_native_fp16", "--mdxc_overlap", "2", "--mdxc_batch_size", "4"]),
    "htdemucs": ("htdemucs.yaml", ["--demucs_shifts", "1"]),
}
SEP_FALLBACKS = ("roformer_fp32", "htdemucs")
SEP_MODEL_DIR = "/content/sep-models"  # notebook pre-downloads here during install
CACHE_VERSION = 6  # bump to invalidate every cached line after a logic change
MIX_VERSION = 2  # bump to re-mix every chunk without regenerating any line

# On a T4: "high" 4.1 s, "fast" 2.8 s per second of speech, same words heard and voice match (3 lines)
TTS_QUALITY = {"fast": {"num_beams": 1, "steps": 15}, "high": {"num_beams": 3, "steps": 25}}

# Everything that changes how a line sounds. Part of every line's cache key.
VOICE_SETTINGS = {
    "tts_model": "IndexTTS-2", "emo_alpha": 1.0, "num_beams": 1, "steps": 15,  # --tts-quality fast (default)
    "spk_prompt": "ref", "emo_prompt": "ref",  # same original clip for timbre + emotion
    "tokens_per_sec_cap": TOKENS_PER_SEC, "takes": 2,
    "tempo_min": TEMPO_MIN, "tempo_max": TEMPO_MAX, "trim_db": -45,
}

TIMINGS: dict[str, float] = {}
DEVICES: dict[str, str] = {}
GPU: dict[str, str] = {}
TMP = Path(tempfile.mkdtemp(prefix="kodama_"))  # scratch files stay off Google Drive
PIECE_S, MARGIN_S = 180.0, 4.0  # separation pieces and their overlap
CHUNK_S = 180.0  # dub chunks, cut in pauses between lines
BENCH_S = 60.0  # separation benchmark excerpt
REWRITE_REQUESTS: list[dict] = []  # lines for the Mac to rewrite when this GPU has no LLM key
REWRITE_CANDIDATES: dict[int, dict] = {}  # the Mac's answers to them (job/rewrite_candidates.json), second pass
DOWNLOADS: dict[str, float] = {}  # one-time weight downloads, never counted as processing
TTS_STAGES: dict[str, float] = {}  # IndexTTS2's own stage times (gpt, s2mel, bigvgan)


# ---------------------------------------------------------------- utils
def log(stage: str, msg: str) -> None:
    print(f"[{stage}] {msg}", flush=True)


class Timer:
    def __init__(self, name: str):
        self.name = name

    def __enter__(self) -> Timer:
        self.t0 = time.time()
        return self

    def __exit__(self, *exc) -> None:
        dt = time.time() - self.t0
        TIMINGS[self.name] = TIMINGS.get(self.name, 0.0) + dt
        log("time", f"{self.name}: {dt:.1f}s")


def ffmpeg(*args: str) -> None:
    r = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *args], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"ffmpeg failed: {' '.join(args)}\n{r.stderr}")


def load(path: Path, channels: int = 2) -> np.ndarray:
    """Load as float32 (n, channels) at SR, resampling via ffmpeg if needed."""
    info = sf.info(str(path))
    if info.samplerate != SR:
        tmp = path.with_suffix(f".{SR}.wav")
        ffmpeg("-i", str(path), "-ar", str(SR), str(tmp))
        path = tmp
    data, _ = sf.read(str(path), dtype="float32", always_2d=True)
    if data.shape[1] != channels:
        data = np.repeat(data.mean(axis=1, keepdims=True), channels, axis=1)
    return data


def save(path: Path, data: np.ndarray) -> None:
    sf.write(str(path), data, SR, subtype="PCM_16")


def fit_len(x: np.ndarray, n: int) -> np.ndarray:
    return x[:n] if len(x) >= n else np.pad(x, ((0, n - len(x)), (0, 0)))


def rms(x: np.ndarray) -> float:
    if x.size == 0:
        return 0.0
    mono = x.mean(axis=1) if x.ndim == 2 else x
    loud = mono[np.abs(mono) > 0.01]  # ignore pauses
    return float(np.sqrt(np.mean(loud**2))) if loud.size > 100 else float(np.sqrt(np.mean(mono**2)))


def fade(x: np.ndarray, fade_in: float = 0.02, fade_out: float = 0.02) -> np.ndarray:
    x = x.copy()
    n_in, n_out = min(int(fade_in * SR), len(x)), min(int(fade_out * SR), len(x))
    if n_in:
        x[:n_in] *= np.linspace(0, 1, n_in, dtype=np.float32)[:, None]
    if n_out:
        x[-n_out:] *= np.linspace(1, 0, n_out, dtype=np.float32)[:, None]
    return x


def dur_of(path: Path) -> float:
    return sf.info(str(path)).duration


def file_hash(path: Path) -> str:
    h = hashlib.sha1()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()[:16]


# ---------------------------------------------------------------- separation
PY_OVERRIDE: list[str] = []
REMIX_ONLY = False


def sep_python(sep_cli: str) -> str:
    """The Python interpreter audio-separator runs in (has torch + onnxruntime-gpu)."""
    if PY_OVERRIDE:
        return PY_OVERRIDE[0]
    try:
        shebang = Path(sep_cli).read_text(errors="ignore").splitlines()[0]
        return shebang[2:].strip().split()[0] if shebang.startswith("#!") else "python3"
    except (OSError, IndexError):
        return "python3"


def probe_separator_device(sep_cli: str) -> str:
    """Ask audio-separator's own Python whether torch/onnxruntime can see the GPU."""
    py = sep_python(sep_cli)
    code = ("import torch\ntry:\n import onnxruntime as o; p=o.get_available_providers()\nexcept Exception: p=[]\n"
            "print('GPU ' + torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'CPU', "
            "'| onnxruntime:', ','.join(p) or 'n/a')")
    r = subprocess.run([py, "-c", code], capture_output=True, text=True)
    return r.stdout.strip() or f"unknown ({r.stderr.strip()[-200:]})"


def _hms(line: str, label: str) -> float | None:
    """Parse audio-separator's own 'Separation duration: HH:MM:SS' style log lines."""
    import re  # noqa: PLC0415

    m = re.search(label + r"[^0-9]*(\d+):(\d+):(\d+(?:\.\d+)?)", line, re.I)
    return int(m[1]) * 3600 + int(m[2]) * 60 + float(m[3]) if m else None


def run_variant(variant: str, wav: Path, sep_cli: str, model_dir: str) -> dict:
    """One separation run: {vocals, bg, seconds (inference), load_s, wall_s}."""
    model, flags = SEP_VARIANTS[variant]
    Path(model_dir).mkdir(parents=True, exist_ok=True)
    if not (Path(model_dir) / model).exists():
        t = time.time()
        subprocess.run([sep_cli, "--download_model_only", "--model_filename", model, "--model_file_dir", model_dir],
                       capture_output=True, text=True)
        DOWNLOADS[f"separation:{model}"] = round(time.time() - t, 1)
    out = TMP / "sep" / variant
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    log("sep", f"{variant}: {model} {' '.join(flags)}")
    t0 = time.time()
    # normalization 1.0: leave the level alone unless it would clip (the default, 0.9,
    # rescales the input and each stem by different amounts)
    r = subprocess.run([sep_cli, str(wav), "--model_filename", model, "--model_file_dir", model_dir,
                        "--output_dir", str(out), "--output_format", "WAV", "--log_level", "info",
                        "--normalization", "1.0", *flags], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    wall = time.time() - t0
    load_s = infer_s = None
    for line in r.stdout.splitlines():
        load_s = _hms(line, "load model duration") if "oad model duration" in line else load_s
        infer_s = _hms(line, "separation duration") if "eparation duration" in line else infer_s
        if any(k in line.lower() for k in ("cuda", "warning", "duration", "error")):
            print("   ", line[:200], flush=True)
    voc = [p for p in out.glob("*.wav") if "(vocals)" in p.name.lower()]
    if r.returncode or not voc:
        raise RuntimeError(f"exit {r.returncode}: {r.stdout.strip()[-250:]}")
    mix = load(wav)
    vocals = fit_len(load(voc[0]), len(mix))
    inst = [p for p in out.glob("*.wav") if "(instrumental)" in p.name.lower()]
    bg = fit_len(load(inst[0]), len(mix)) if inst else mix - vocals
    shutil.rmtree(out, ignore_errors=True)
    return {"variant": variant, "vocals": vocals, "bg": bg, "seconds": infer_s if infer_s is not None else wall,
            "load_s": load_s or 0.0, "wall_s": wall}


def speech_probs(x: np.ndarray, res: Path, job: Path, sep_cli: str) -> np.ndarray:
    tmp = TMP
    tmp.mkdir(exist_ok=True)
    save(tmp / "probs.wav", x)
    r = subprocess.run([sep_python(sep_cli), str(job / "vad.py"), "--audio", str(tmp / "probs.wav"), "--probs",
                        "--out", str(tmp / "probs.npy")], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"VAD failed: {r.stderr.strip()[-200:]}")
    return np.load(tmp / "probs.npy")


def bleed_metrics(r: dict, ref_vocals: np.ndarray, ref_p: np.ndarray, probs) -> dict:
    """No ground-truth stems exist, so bleed is measured three ways. The first needs no
    reference audio; the other two use the fp32 RoFormer vocals as the reference."""
    bg_p = probs(r["bg"])
    n = min(len(ref_p), len(bg_p))
    talk, quiet = ref_p[:n] > 0.5, ref_p[:n] < 0.1
    k = int(512 / 16000 * SR)
    pick = lambda x, m: np.concatenate([x[i * k : (i + 1) * k].mean(axis=1) for i in np.where(m)[0]]  # noqa: E731
                                       or [np.zeros(1)])
    v, g = pick(ref_vocals, talk).astype(np.float64), pick(r["bg"], talk).astype(np.float64)
    gain = abs(float(g @ v)) / (float(v @ v) + 1e-9)
    lvl = lambda x: 20 * np.log10(float(np.sqrt(np.mean(x.astype(np.float64) ** 2))) + 1e-6)  # noqa: E731
    return {"speech_in_bg": round(float((bg_p[:n][talk] > 0.5).mean()) if talk.any() else 0.0, 4),
            "voice_in_bg_db": round(20 * np.log10(gain + 1e-4), 1),
            "music_in_vocals_db": round(lvl(pick(r["vocals"], quiet)) - lvl(pick(r["vocals"], talk)), 1)}


def benchmark_separation(wav: Path, job: Path, res: Path, sep_cli: str, model_dir: str, clip_s: float) -> tuple[dict, dict]:
    """Run every variant on this clip; keep the fastest whose bleed is similar to fp32."""
    probs = lambda x: speech_probs(x, res, job, sep_cli)  # noqa: E731
    base = run_variant("roformer_fp32", wav, sep_cli, model_dir)
    ref_v, ref_p = base["vocals"], probs(base["vocals"])
    best, rows, b = base, [], None
    for name in SEP_VARIANTS:
        try:
            r = base if name == "roformer_fp32" else run_variant(name, wav, sep_cli, model_dir)
            m = bleed_metrics(r, ref_v, ref_p, probs)
        except Exception as e:  # noqa: BLE001 - one failing variant must not stop the dub
            rows.append({"variant": name, "error": str(e)[-250:], "similar": False})
            log("sep", f"{name} failed: {str(e)[-200:]}")
            continue
        b = b or m
        ok = (m["speech_in_bg"] <= b["speech_in_bg"] + 0.03 and m["voice_in_bg_db"] <= max(b["voice_in_bg_db"] + 3, -30)
              and m["music_in_vocals_db"] <= max(b["music_in_vocals_db"] + 3, -45))
        rows.append({"variant": name, "seconds": round(r["seconds"], 1), "model_load_s": round(r["load_s"], 1),
                     "s_per_s": round(r["seconds"] / clip_s, 3), **m, "similar": bool(ok)})
        log("sep", f"{name}: {rows[-1]}")
        if ok and r["seconds"] < best["seconds"]:
            best = r
    return best, {"choice": best["variant"], "results": rows,
                  "rule": "fastest with speech_in_bg <= fp32 + 3 points, voice_in_bg <= max(fp32 + 3 dB, -30 dB), "
                          "music_in_vocals <= max(fp32 + 3 dB, -45 dB)"}


def sep_pieces(total: float, keep: list[dict]) -> list[tuple[float, float]]:
    """~3-minute pieces covering everything except the kept-original ranges."""
    out, t = [], 0.0
    for r in sorted(keep, key=lambda r: r["start"]) + [{"start": total, "end": total}]:
        if r["start"] - t > 0.05:
            n = max(1, -(-int((r["start"] - t) * 1000) // int(PIECE_S * 1000 + 20000)))
            edges = np.linspace(t, r["start"], n + 1)
            out += [(round(float(x), 3), round(float(y), 3)) for x, y in zip(edges, edges[1:])]
        t = max(t, r["end"])
    return out


def save_flac(path: Path, x: np.ndarray, sr: int = SR) -> None:
    """Atomic: a file that exists is complete, even if Colab dies while writing."""
    tmp = path.with_suffix(".part")
    sf.write(str(tmp), np.clip(x, -1, 1), sr, format="FLAC", subtype="PCM_16")
    tmp.replace(path)


def write_json(path: Path, data) -> None:
    tmp = path.with_suffix(".part")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1))
    tmp.replace(path)


def separate(job: Path, res: Path, sep_cli: str, model_dir: str, choice: str | None, benchmark: bool, keep: list[dict],
             lines: list[dict]) -> tuple[np.ndarray, np.ndarray, np.ndarray, str, dict | None]:
    """Whole-file separation in cached pieces. Returns (vocals, background, original, key,
    benchmark). Inside kept-original ranges vocals are silent and background = original."""
    audio_hash = file_hash(job / "clip_audio.flac")
    wav = TMP / "clip_audio.wav"
    ffmpeg("-i", str(job / "clip_audio.flac"), "-ar", str(SR), "-ac", "2", "-c:a", "pcm_s16le", str(wav))
    orig = load(wav)
    n, total = len(orig), len(orig) / SR
    sdir = res / "separation"
    sdir.mkdir(exist_ok=True)
    meta_p, bench = sdir / "meta.json", None
    meta = json.loads(meta_p.read_text()) if meta_p.exists() else {}
    if meta.get("audio") == audio_hash and meta.get("variant") in SEP_VARIANTS:
        bench = meta.get("benchmark")  # one variant for the whole file, also across resumes
    else:
        shutil.rmtree(sdir)
        sdir.mkdir()
        variant = choice if choice in SEP_VARIANTS else "roformer_fp16_overlap2"
        if benchmark:
            # the busiest minute of dialogue
            starts = [l["start"] for l in lines if l["start"] + BENCH_S <= total] or [0.0]
            t0 = max(starts, key=lambda t: sum(t <= l["start"] < t + BENCH_S for l in lines))
            cut = TMP / "bench.wav"
            save(cut, orig[int(t0 * SR) : int((t0 + BENCH_S) * SR)])
            t = time.time()
            try:
                _, bench = benchmark_separation(cut, job, res, sep_cli, model_dir, dur_of(cut))
                bench["excerpt"] = [round(t0, 1), round(t0 + BENCH_S, 1)]
                variant = bench["choice"]
            except Exception as e:  # noqa: BLE001
                log("sep", f"benchmark failed ({str(e)[-200:]}); separating normally")
            TIMINGS["separation_benchmark"] = time.time() - t
        meta = {"audio": audio_hash, "variant": variant, "benchmark": bench}
        write_json(meta_p, meta)
    variant = meta["variant"]
    key = f"{audio_hash}|{variant}"

    pieces = sep_pieces(total, keep)
    vocals, bg = np.zeros_like(orig), orig.copy()
    todo = [p for p in pieces if not all((sdir / f"{p[0]:.3f}_{p[1]:.3f}_{x}.flac").exists() for x in "vb")]
    if todo and not (sep_cli and Path(sep_cli).exists()):  # setup skipped it (re-dub), but the cache was not enough
        log("sep", "the separation is not all cached after all: installing audio-separator now")
        subprocess.run(["bash", str(job / "setup_runtime.sh")], env={**os.environ, "SETUP_SKIP_SEPARATOR": "0"},
                       check=True)
        sep_cli = shutil.which("audio-separator") or sep_cli
    DEVICES["separation"] = probe_separator_device(sep_cli) if todo else "cached"
    log("sep", f"{variant}: {len(pieces)} piece(s), {len(pieces) - len(todo)} already done; device {DEVICES['separation']}")
    done_s, t0 = 0.0, time.time()
    left_s = sum(b - a for a, b in todo)
    for a, b in pieces:
        f = {x: sdir / f"{a:.3f}_{b:.3f}_{x}.flac" for x in "vb"}
        i, j = int(round(a * SR)), min(n, int(round(b * SR)))
        if (a, b) in todo:
            lead = min(MARGIN_S, a)
            i0, j1 = i - int(lead * SR), min(n, j + int(MARGIN_S * SR))
            cut, r = TMP / "piece.wav", None
            save(cut, orig[i0:j1])
            for v in dict.fromkeys([variant, *SEP_FALLBACKS]):
                try:
                    r = run_variant(v, cut, sep_cli, model_dir)
                    break
                except RuntimeError as e:
                    log("sep", f"{v} failed ({str(e)[-200:]}); trying the next")
            if r is None:
                raise RuntimeError("Vocal separation failed with all models.")
            if r["variant"] != variant and todo.index((a, b)) == 0 and len(todo) == len(pieces):
                variant = meta["variant"] = r["variant"]
                key = f"{audio_hash}|{variant}"
                write_json(meta_p, meta)
            k = i - i0
            save_flac(f["v"], r["vocals"][k : k + j - i])
            save_flac(f["b"], r["bg"][k : k + j - i])
            TIMINGS["separation"] = TIMINGS.get("separation", 0.0) + r["seconds"]
            TIMINGS["separation_model_load"] = TIMINGS.get("separation_model_load", 0.0) + r["load_s"]
            done_s += b - a
            rate = (time.time() - t0) / done_s
            log("sep", f"piece {pieces.index((a, b)) + 1}/{len(pieces)} done ({mmss(a)}-{mmss(b)}); separation "
                       f"finishes in ~{(left_s - done_s) * rate / 60:.0f} min")
        # always use the saved files, so a resumed run works on identical audio
        vocals[i:j] = fit_len(sf.read(str(f["v"]), dtype="float32", always_2d=True)[0], j - i)
        bg[i:j] = fit_len(sf.read(str(f["b"]), dtype="float32", always_2d=True)[0], j - i)
    if not (res / "vocals.flac").exists() or todo:
        small = TMP / "vocals16.flac"  # 16 kHz mono is all the VAD and the evaluator need
        save(TMP / "vocals.wav", vocals)
        ffmpeg("-i", str(TMP / "vocals.wav"), "-af", "pan=mono|c0=0.5*c0+0.5*c1", "-ar", "16000",
               "-sample_fmt", "s16", str(small))
        shutil.copy2(small, res / "vocals.part")
        (res / "vocals.part").replace(res / "vocals.flac")
    return vocals, bg, orig, key, bench


def mmss(t: float) -> str:
    return f"{int(t // 60)}:{int(t % 60):02d}"


# ---------------------------------------------------------------- dual-speaker VAD
def speech_segments(x: np.ndarray, offset: float) -> list[tuple[float, float]]:
    mono = x.mean(axis=1) if x.ndim == 2 else x
    win, hop = int(0.02 * SR), int(0.01 * SR)
    if len(mono) < win:
        return []
    frames = np.lib.stride_tricks.sliding_window_view(mono, win)[::hop]
    db = 20 * np.log10(np.sqrt((frames**2).mean(axis=1)) + 1e-9)
    thr = max(db.max() - 30, -50)
    voiced = db > thr
    segs, start = [], None
    for i, v in enumerate(np.append(voiced, False)):
        t = offset + i * hop / SR
        if v and start is None:
            start = t
        elif not v and start is not None:
            if segs and start - segs[-1][1] < 0.12:  # bridge tiny gaps
                segs[-1] = (segs[-1][0], t)
            else:
                segs.append((start, t))
            start = None
    return [s for s in segs if s[1] - s[0] >= 0.08]


def refine_split_groups(lines: list[dict], vocals: np.ndarray) -> None:
    groups: dict[int, list[dict]] = {}
    for ln in lines:
        if "group" in ln:
            groups.setdefault(ln["group"]["id"], []).append(ln)
    for members in groups.values():
        members.sort(key=lambda l: l["group"]["index"])
        g = members[0]["group"]
        gs, ge = g["start"], g["end"]
        segs = speech_segments(vocals[int(gs * SR) : int(ge * SR)], gs)
        gaps = [(a[1], b[0]) for a, b in zip(segs, segs[1:])]
        need = len(members) - 1
        label = " / ".join(m["sub_text"] for m in members)
        if len(gaps) < need:
            log("vad", f"no clear pause in '{label}' -> keeping proportional split")
            continue
        cuts, last = [], gs
        for k in range(need):
            prop = members[k]["end"]  # proportional boundary from prepare
            cands = [gp for gp in gaps if gp[0] > last]
            if not cands:
                break
            # prefer long pauses close to the proportional point
            best = max(cands, key=lambda gp: (gp[1] - gp[0]) * (1 - min(0.9, abs((gp[0] + gp[1]) / 2 - prop) / (ge - gs))))
            cuts.append((best[0] + best[1]) / 2)
            last = best[1]
        if len(cuts) < need:
            log("vad", f"could not place all cuts in '{label}' -> keeping proportional split")
            continue
        bounds = [gs, *cuts, ge]
        for m, a, b in zip(members, bounds, bounds[1:]):
            old = (m["start"], m["end"])
            m["start"], m["end"], m["duration"] = round(a, 3), round(b, 3), round(b - a, 3)
            m["split_method"] = "vad"
            log("vad", f"#{m['id']} '{m['sub_text']}': {old[0]:.2f}-{old[1]:.2f} -> {a:.2f}-{b:.2f}")


# ---------------------------------------------------------------- Japanese voice spans
def measure_voice(lines: list[dict], res: Path, job: Path, sep_cli: str, total: float) -> None:
    """Silero VAD (colab/vad.py, run in audio-separator's Python which has onnxruntime)
    on the separated vocals -> each dubbed line's Japanese voice start/end. The English
    line is placed at that start and sized to that span (not the subtitle slot)."""
    sys.path.insert(0, str(job))
    import vad  # noqa: PLC0415  (pure numpy for line_windows; onnx only in the subprocess)

    wins = vad.line_windows(lines, total)
    tmp = TMP
    tmp.mkdir(exist_ok=True)
    (tmp / "vad_windows.json").write_text(json.dumps([{"id": i, "a": a, "b": b} for i, (a, b) in wins.items()]))
    with Timer("vad"):
        r = subprocess.run([sep_python(sep_cli), str(job / "vad.py"), "--audio", str(res / "vocals.flac"),
                            "--windows", str(tmp / "vad_windows.json"), "--out", str(tmp / "vad_spans.json")],
                           capture_output=True, text=True)
    spans = json.loads((tmp / "vad_spans.json").read_text()) if r.returncode == 0 else {}
    if r.returncode:
        log("vad", f"VAD on vocals failed ({r.stderr.strip()[-200:]}); using prepare's estimates / subtitle slots")
    DEVICES["vad"] = "CPU (onnxruntime Silero)"
    shifts = []
    for ln in lines:
        ln["vad_window"] = round(wins[ln["id"]][0], 3)
        sp = spans.get(str(ln["id"]))
        if sp and sp[1] - sp[0] >= 0.3:
            ln["place"], ln["place_end"], ln["voice_source"] = sp[0], sp[1], "vad on separated vocals"
        elif ln.get("jp_start") is not None:
            ln["place"], ln["place_end"], ln["voice_source"] = ln["jp_start"], ln["jp_end"], "prepare estimate (mix)"
        else:
            ln["place"], ln["place_end"], ln["voice_source"] = ln["start"], ln["end"], "subtitle slot (no voice found)"
        ln["target_w"] = round(ln["place_end"] - ln["place"], 3)
        if not ln["skip"]:
            shifts.append(ln["place"] - ln["start"])
    # run-on room: free time after the Japanese end before the next line's voice starts
    by_time = sorted(lines, key=lambda l: l["place"])
    for k, ln in enumerate(by_time):
        nxt = by_time[k + 1]["place"] if k + 1 < len(by_time) else total
        # "cut off" fix (room_s): more of the gap; a line the script lets borrow the silence after it (borrow_s, set by
        # prepare only for lines longer than their own Japanese speech allows, so other lines keep their cache key)
        room = max(RUNON_S, min(MAX_ROOM_S, float(ln.get("room_s") or ln.get("borrow_s") or 0)))
        ln["free_after"] = round(max(0.0, nxt - GAP_TO_NEXT - ln["place_end"]), 3)  # a timing retake may use more
        ln["runon"] = round(float(np.clip(nxt - GAP_TO_NEXT - ln["place_end"], 0.0, room)), 3)
    by_id = {l["id"]: l for l in lines}
    for ln in lines:  # "wrong emotion" fix: another clip of the same character as the emotion reference
        if (o := by_id.get(ln.get("emo_ref_line"))) is not None and o is not ln:
            ln["emo_ref_window"] = [o["place"], o["place_end"], o["start"], o["end"]]
    if shifts:
        log("vad", f"Japanese voice starts {np.median(shifts) * 1000:+.0f} ms after the subtitle (median over "
                   f"{len(shifts)} dubbed lines); English is placed there")


# ---------------------------------------------------------------- speaker voice bank
DISAGREEMENTS: list[dict] = []
BANK_MIN_S, BANK_MAX_S = 6.0, 10.0
BANK_GAP_S = 0.2
SHOUT_DB = 5.0  # lines this much louder than the speaker's median are "shouting": not used for timbre
MIN_SNR_DB = 3.0  # vocals vs background in the line span; below = music bleed, avoid for timbre


LIB_OWN_S = 4.0  # a character with less clean speech of its own in the clip uses the series' library reference
LIB_NAME_SIM, LIB_NAME_MARGIN, LIB_NAME_MIN_S = 0.6, 0.1, 1.0  # naming an unnamed voice after a library character


BORROW_LIB_SIM = 0.5  # a library voice at least this close is preferred to a built-in one
BUILTIN_DIR: Path | None = None  # IndexTTS2's example voices (indextts/examples/voice_*.wav), set in main()
BUILTIN_EMBS: dict[str, np.ndarray] = {}


def builtin_voices() -> list[Path]:
    return sorted(BUILTIN_DIR.glob("voice_*.wav")) if BUILTIN_DIR and BUILTIN_DIR.is_dir() else []


def borrow_voice(name: str, ids: list[int], embs: dict, lib: dict, job: Path) -> tuple[str, Path, float] | None:
    """A character with too little clean speech of its own: the closest voice of this series' library (another
    character, by embedding), else the closest built-in voice (similar gender / age). (source, file, similarity)."""
    es = [embs[i] for i in ids if embs.get(i) is not None]
    if not es:
        return None
    u = np.mean(es, axis=0)
    u = u / (np.linalg.norm(u) + 1e-9)
    unit = lambda v: np.asarray(v, dtype=np.float64) / (np.linalg.norm(v) + 1e-9)  # noqa: E731
    libc = sorted(((float(u @ unit(c["centroid"])), f"library:{n}", job / "library" / c["file"])
                   for n, c in lib.get("characters", {}).items()
                   if n != name and c.get("file") and c.get("centroid") and not c.get("borrowed")
                   and (job / "library" / c["file"]).exists()), reverse=True)
    if libc and libc[0][0] >= BORROW_LIB_SIM:
        return libc[0][1], libc[0][2], libc[0][0]
    bi = sorted(((float(u @ unit(e)), f"builtin:{n}", BUILTIN_DIR / n) for n, e in BUILTIN_EMBS.items()), reverse=True)
    best = (bi or libc)[:1]
    return (best[0][1], best[0][2], best[0][0]) if best else None


FORCED_MAX_S = 8.0  # the "Re-dub in <name>'s voice" reference stops growing here


def force_banks(lines: list[dict], speakers: list[dict], res: Path, vocals: np.ndarray | None = None,
                bg: np.ndarray | None = None) -> int:
    """The "Re-dub in <name>'s voice" fix (force_bank: the user picked that character for this line): the line uses
    that character's voice, never its own clip. v1.0.8: the reference is built from that character's clearest lines
    in this job (lines the user named themselves first, then the longest clean ones; never the line itself), else
    the character's voice bank / saved voice."""
    banks = {s["name"]: s["bank"] for s in speakers if s.get("type", "character") == "character" and s.get("bank")}
    n = 0
    for ln in lines:
        name = ln.get("character")
        if not ln.get("force_bank") or ln["skip"] or not name:
            continue
        f = None
        if vocals is not None and bg is not None:
            own = [m for m in lines if m is not ln and not m["skip"] and m.get("character") == name
                   and not m.get("force_bank") and clean_s(m, vocals, bg) >= NEAR_MIN_LINE_S]
            own.sort(key=lambda m: (m.get("character_confidence") != "manual", -(m["place_end"] - m["place"])))
            pick, total = [], 0.0
            for m in own:
                if total >= FORCED_MAX_S:
                    break
                pick.append(m)
                total += m["place_end"] - m["place"] + BANK_GAP_S
            if pick:
                import character_bank as cb  # noqa: PLC0415

                d = res / "voices" / "chosen"
                d.mkdir(parents=True, exist_ok=True)
                f = d / f"{re.sub(r'[^A-Za-z0-9]+', '_', name).strip('_') or 'voice'}.wav"
                pieces = [vocals[int(m["place"] * SR) : int(m["place_end"] * SR)]
                          for m in sorted(pick, key=lambda m: m["place"])]
                save(f, cb.assemble_bank(pieces, SR))
                ln["voice_from"] = [m["id"] for m in pick]
        if f is None and (b := banks.get(name)) and (res / b["file"]).exists():
            f = res / b["file"]
        if f is None:
            continue
        ln["spk_ref"], ln["spk_ref_hash"], ln["speaker"] = str(f), file_hash(f), name
        ln["spk_bank"] = str(f.relative_to(res))
        n += 1
    return n


def load_library(job: Path) -> dict:
    """The series' voice library shipped by prepare (job/library/index.json, M6); {} without one."""
    p = job / "library" / "index.json"
    if not p.exists():
        return {}
    lib = json.loads(p.read_text())
    alias = {}
    for name, c in lib.get("characters", {}).items():
        for n in (name, *c.get("aliases", [])):
            alias[n.strip().lower()] = name
    lib["alias"] = alias
    return lib


def library_char(lib: dict, name: str) -> tuple[str, dict] | None:
    n = lib.get("alias", {}).get((name or "").strip().lower())
    return (n, lib["characters"][n]) if n else None


def name_by_library(lines: list[dict], embs: dict, lib: dict) -> None:
    """Lines no subtitle or LLM named get the library character they clearly sound like."""
    cents = {n: np.array(c["centroid"]) for n, c in lib.get("characters", {}).items() if c.get("centroid")}
    if not cents:
        return
    import character_bank as cb  # noqa: PLC0415

    for ln in lines:
        e = embs.get(ln["id"])
        if cb.is_character(ln["voice_of"]) or ln.get("character_override") or e is None \
                or ln["place_end"] - ln["place"] < LIB_NAME_MIN_S:
            continue
        u = e / (np.linalg.norm(e) + 1e-9)
        sims = sorted(((float(u @ c), n) for n, c in cents.items()), reverse=True)
        if sims[0][0] >= LIB_NAME_SIM and (len(sims) == 1 or sims[0][0] - sims[1][0] >= LIB_NAME_MARGIN):
            ln["voice_of"] = ln["character"] = sims[0][1]
            ln["character_confidence"] = "voice library"
            log("spk", f"#{ln['id']}: sounds like {sims[0][1]} (voice library, {sims[0][0]:.2f})")


def speaker_bank(lines: list[dict], vocals: np.ndarray, bg: np.ndarray, res: Path, job: Path, sep_cli: str,
                 sep_key: str, threshold: float | None = None, trust: bool = True) -> list[dict]:
    """One voice per character: lines grouped by Gemini's character name share one 6-10 s
    reference built from that character's cleanest, calmest, longest lines (character_bank.py).
    Lines that don't sound like their character are only listed. Unnamed minor speakers are
    grouped by voice. Sets ln["speaker"] and ln["spk_ref"] (+ hash for the cache key)."""
    import character_bank as cb  # noqa: PLC0415

    cache_p = res / "voicebank.json"
    lib = load_library(job)
    ident = hashlib.sha1(json.dumps([CACHE_VERSION, cb.VERSION, threshold, trust, *[[l["id"], l["place"], l["place_end"], l["skip"],
                         l.get("character"), l.get("speaker_like"), l.get("character_override")] for l in lines],
                         *([lib["digest"]] if lib.get("digest") else []),
                         "borrow1", "own1", [p.name for p in builtin_voices()]]).encode()).hexdigest()
    if cache_p.exists() and (c := json.loads(cache_p.read_text()))["ident"] == ident + sep_key:
        for ln in lines:
            ln.update(c["lines"].get(str(ln["id"]), {}))
            if ln.get("spk_bank"):
                ln["spk_ref"] = str(res / ln["spk_bank"])
        DISAGREEMENTS.extend(c["disagreements"])
        LINE_EMBS.clear()
        LINE_EMBS.update({int(k): np.array(v) for k, v in (c.get("embs") or {}).items()})
        log("spk", f"cached voice bank: {len(c['info'])} speakers")
        return c["info"]
    import speaker_embed as se  # noqa: PLC0415  (clustering is numpy-only; embedding runs in a subprocess)

    dubbed = [l for l in lines if not l["skip"]]
    tmp = TMP / "spk_orig"
    tmp.mkdir(parents=True, exist_ok=True)
    items = []
    for ln in dubbed:
        p = tmp / f"{ln['id']}.wav"
        save(p, vocals[int(ln["place"] * SR) : int(ln["place_end"] * SR)])
        items.append({"id": ln["id"], "path": str(p)})
    builtins = builtin_voices()
    items += [{"id": -k - 1, "path": str(p)} for k, p in enumerate(builtins)]  # the built-in voices, to borrow from
    (tmp / "items.json").write_text(json.dumps(items))
    with Timer("speakers"):
        r = subprocess.run([sep_python(sep_cli), str(job / "speaker_embed.py"), "--embed", str(tmp / "items.json"),
                            "--out", str(tmp / "embs.json"), "--device", EMB_DEVICE], capture_output=True, text=True)
    if r.returncode:
        log("spk", f"speaker embedding failed ({r.stderr.strip()[-200:]}); every line keeps its own voice clip")
        return []
    data = json.loads((tmp / "embs.json").read_text())
    DEVICES["speaker_embeddings"] = data["device"]
    embs = {int(k): (None if v is None else np.array(v)) for k, v in data["embs"].items()}
    LINE_EMBS.clear()
    LINE_EMBS.update({i: e for i, e in embs.items() if i >= 0 and e is not None})
    BUILTIN_EMBS.clear()
    for k, p in enumerate(builtins):
        if (e := embs.pop(-k - 1, None)) is not None:
            BUILTIN_EMBS[p.name] = e
    everyone, by_all = dubbed, {ln["id"]: ln for ln in dubbed}
    vdir = res / "voices"
    vdir.mkdir(exist_ok=True)
    for old in vdir.glob("*.wav"):  # references of an earlier grouping
        old.unlink()
    ldir = res / "library"  # clean, confirmed lines at full rate, for the series' voice library on the Mac
    ldir.mkdir(exist_ok=True)
    for old in ldir.glob("*.flac"):
        old.unlink()
    for ln in dubbed:
        for k in ("speaker", "spk_ref", "spk_ref_hash", "spk_bank"):
            ln.pop(k, None)
    named: list[dict] = []
    if trust:
        for ln in dubbed:  # a manual speaker_like means "same character as that line"
            seen, t = set(), ln
            while t.get("speaker_like") in by_all and t["id"] not in seen:
                seen.add(t["id"])
                t = by_all[t["speaker_like"]]
            ln["voice_of"] = t.get("character") or "unknown"
        name_by_library(dubbed, embs, lib)
        mine = [ln for ln in dubbed if cb.is_character(ln["voice_of"])]
        feats = {}
        for ln in mine:
            a, b = int(ln["place"] * SR), int(ln["place_end"] * SR)
            feats[ln["id"]] = cb.features(vocals[a:b].mean(axis=1), bg[a:b].mean(axis=1), SR)
        chars, flags = cb.build([{**ln, "character": ln["voice_of"]} for ln in mine], feats, embs)
        DISAGREEMENTS.extend(flags)
        # Keep each character's previous reference if all its source lines still belong to it:
        # the same audio gives the same hash, so moving a few lines to another character only
        # regenerates those lines, not everyone who speaks with that voice.
        prev = json.loads(cache_p.read_text()).get("info", []) if cache_p.exists() else []
        prev_banks = {x["name"]: x["bank"] for x in prev if x.get("type") == "character" and x.get("bank")}
        for c in chars:
            old = prev_banks.get(c["name"])
            if old and old["lines"] and all(i in by_all and by_all[i]["voice_of"] == c["name"] for i in old["lines"]):
                if old["lines"] != c["bank_lines"]:
                    log("spk", f"{c['name']}: keeping the previous voice reference (lines {old['lines']})")
                c["bank_lines"], c["bank_shouted"] = old["lines"], old.get("shouted", c.get("bank_shouted"))
                c["bank_warning"] = None
        for k, c in enumerate(chars):
            ms = [by_all[i] for i in c["lines"]]
            bank = None
            for i in c.get("clean_lines", []):
                a, b = int(by_all[i]["place"] * SR), int(by_all[i]["place_end"] * SR)
                save_flac(ldir / f"{i}.flac", vocals[a:b].mean(axis=1))
            own_s = sum(feats[i]["dur"] for i in c["bank_lines"])
            lc = library_char(lib, c["name"])
            if lc and own_s >= LIB_OWN_S and not lc[1].get("always"):  # M7e: a voice the user chose / kept is always used
                lc = None
            stem = re.sub(r'[^A-Za-z0-9]+', '_', c['name']).strip('_') or 'voice'
            remembered = lc[1].get("borrowed") if lc else None  # a voice given earlier, kept for the series
            if remembered and remembered.startswith("builtin:") and not lc[1].get("file"):
                bf = BUILTIN_DIR / remembered.split(":", 1)[1] if BUILTIN_DIR else None
                lc = (lc[0], {**lc[1], "builtin_path": bf}) if bf and bf.exists() else None
            borrow = None
            if not lc and own_s < LIB_OWN_S:
                borrow = borrow_voice(c["name"], c["lines"], embs, lib, job)
            if lc and lc[1].get("builtin_path"):
                borrow = (remembered, lc[1]["builtin_path"], None)
            elif lc and lc[1].get("file") and (job / "library" / lc[1]["file"]).exists():
                f = vdir / f"{k + 1:02d}_{stem}_library.wav"
                shutil.copy2(job / "library" / lc[1]["file"], f)
                bank = {"file": f"voices/{f.name}", "seconds": round(dur_of(f), 2), "lines": [], "shouted": [],
                        "snr_db": lc[1].get("snr_db"), "source": "borrowed" if remembered else "library",
                        "library_character": lc[0], **({"borrowed_from": remembered} if remembered else {}),
                        "library_clips": lc[1].get("clips", []), "own_clean_s": round(own_s, 2),
                        "excluded_noisy": c.get("excluded_noisy", []), "excluded_other_voice": c.get("excluded_other_voice", [])}
                log("spk", f"{c['name']}: " + ("the voice chosen for the series" if lc[1].get("always") else
                                               f"the voice given earlier ({remembered})" if remembered else
                                               f"{own_s:.1f} s of its own clean speech: the series' library reference")
                    + f" ({bank['seconds']} s)")
                h = file_hash(f)
            if borrow and bank is None:
                src, path, sim = borrow
                f = vdir / f"{k + 1:02d}_{stem}_borrowed.wav"
                shutil.copy2(path, f)
                bank = {"file": f"voices/{f.name}", "seconds": round(dur_of(f), 2), "lines": [], "shouted": [],
                        "snr_db": None, "source": "borrowed", "borrowed_from": src, "own_clean_s": round(own_s, 2),
                        "similarity": None if sim is None else round(sim, 3)}
                log("spk", f"{c['name']}: only {own_s:.1f} s of clean speech; a matching voice instead ({src})")
                h = file_hash(f)
            elif bank is None and c["bank_lines"]:
                f = vdir / f"{k + 1:02d}_{re.sub(r'[^A-Za-z0-9]+', '_', c['name']).strip('_') or 'voice'}.wav"
                save(f, cb.assemble_bank([vocals[int(by_all[i]["place"] * SR) : int(by_all[i]["place_end"] * SR)]
                                          for i in c["bank_lines"]], SR))
                bank = {"file": f"voices/{f.name}", "seconds": round(dur_of(f), 2), "lines": c["bank_lines"],
                        "shouted": c["bank_shouted"],
                        "snr_db": round(float(np.mean([feats[i]["snr_db"] for i in c["bank_lines"]])), 1),
                        "source": "clip", "from_lines": [f"#{i} {by_all[i]['sub_text']}" for i in c["bank_lines"]],
                        "excluded_noisy": c.get("excluded_noisy", []), "excluded_other_voice": c.get("excluded_other_voice", [])}
                h = file_hash(f)
            for ln in ms:
                ln["speaker"] = c["name"]
                if bank:
                    ln["spk_ref"], ln["spk_ref_hash"], ln["spk_bank"] = str(f), h, bank["file"]
            named.append({"speaker": c["name"], "name": c["name"], "type": "character", "lines": c["lines"],
                          "line_count": len(ms), "seconds": c["seconds"], "bank": bank, "merged": [], "characters": [c["name"]],
                          "jp_consistency": c["jp_consistency"], "consistency": None,
                          "note": None if bank else (c.get("bank_warning") or "too little clean speech: lines keep their own clip as voice"),
                          "warning": None if bank else (c.get("bank_warning") or "no good voice reference; its lines keep their own clip as the voice"),
                          "flagged": [x["line"] for x in flags if x["character"] == c["name"]],
                          "samples": [f"#{l['id']} {l['sub_text']}" for l in sorted(
                              sorted(ms, key=lambda l: -l["target_w"])[:3], key=lambda l: l["place"])]})
        dubbed = [ln for ln in dubbed if not cb.is_character(ln["voice_of"])]
    durs = {ln["id"]: ln["place_end"] - ln["place"] for ln in dubbed}
    order = [ln["id"] for ln in dubbed]
    chars = {ln["id"]: ln.get("character") or "unknown" for ln in dubbed}
    if not trust:  # guessed by the weak fallback model: names are labels, not constraints
        log("spk", "speaker names come from a weak Gemini model: grouping by voice only")
        chars = {}
    forced = {ln["id"]: ln["speaker_like"] for ln in dubbed if ln.get("speaker_like") in durs}
    manual = {ln["id"]: ln["character"] for ln in dubbed if ln.get("character_override") and ln["id"] not in forced}
    th = threshold or se.SPEAKER_THRESHOLD
    labels, info = se.cluster_speakers({i: embs.get(i) for i in order}, durs, order, threshold=th, characters=chars, forced=forced,
                                       forced_character=manual, hints={ln["id"]: ln.get("character") for ln in dubbed})
    for i in manual:
        if i not in labels:
            log("spk", f"#{i}: no voice group for the manual character {manual[i]!r}; it keeps its own clip")
    if trust:
        rename = {x["speaker"]: f"Minor {x['speaker'][1:]}" for x in info}
        labels = {i: rename[v] for i, v in labels.items()}
        for x in info:
            x["speaker"], x["type"] = rename[x["speaker"]], "minor speaker (grouped by voice)"
    else:
        DISAGREEMENTS.extend(se.speaker_disagreements(labels, info, embs, chars, forced, th))
    by_id = {ln["id"]: ln for ln in dubbed}

    for spk in info:
        members = [by_id[i] for i in spk["lines"]]
        for ln in members:
            ln["speaker"] = spk["speaker"]
        if spk["seconds"] < se.MIN_SPEAKER_AUDIO:
            spk["bank"] = None
            spk["note"] = "too little audio and no close speaker: lines keep their own clip as voice"
            continue
        # lines placed by character or speaker_like use the bank but never feed it
        placed = {x["line"] for x in spk.get("added", [])}
        voices = [ln for ln in members if embs.get(ln["id"]) is not None and ln["id"] not in placed]
        cent = np.mean([embs[ln["id"]] for ln in voices], axis=0)
        cent /= np.linalg.norm(cent) + 1e-9
        cands = []
        for ln in voices:
            a, b = int(ln["place"] * SR), int(ln["place_end"] * SR)
            v, g = vocals[a:b], bg[a:b]
            lvl = 20 * np.log10(rms(v) + 1e-9)
            snr = lvl - 20 * np.log10(rms(g) + 1e-9)
            cands.append({"ln": ln, "snr": snr, "lvl": lvl, "sim": float(embs[ln["id"]] @ cent), "dur": (b - a) / SR})
        med = float(np.median([c["lvl"] for c in cands]))
        for c in cands:
            c["shout"] = c["lvl"] > med + SHOUT_DB
            c["score"] = 2 * c["sim"] + np.clip(c["snr"], -10, 30) / 10 - (3 if c["shout"] else 0) \
                - (2 if c["snr"] < MIN_SNR_DB else 0)
        chosen, total = [], 0.0
        for c in sorted(cands, key=lambda c: -c["score"]):
            if total >= BANK_MIN_S:
                break
            if total + c["dur"] > BANK_MAX_S and total > 0:
                continue
            chosen.append(c)
            total += c["dur"] + BANK_GAP_S
        chosen.sort(key=lambda c: c["ln"]["place"])
        gap = np.zeros((int(BANK_GAP_S * SR), 2), dtype=np.float32)
        parts = []
        for c in chosen:
            ln = c["ln"]
            parts += [fade(vocals[int(ln["place"] * SR) : int(ln["place_end"] * SR)], 0.02, 0.02), gap]
        bank = vdir / f"{spk['speaker'].replace(' ', '_')}.wav"
        save(bank, np.concatenate(parts[:-1]))
        h = file_hash(bank)
        for ln in members:
            ln["spk_ref"], ln["spk_ref_hash"], ln["spk_bank"] = str(bank), h, f"voices/{bank.name}"
        spk["bank"] = {"file": f"voices/{bank.name}", "seconds": round(dur_of(bank), 2),
                       "lines": [c["ln"]["id"] for c in chosen],
                       "snr_db": round(float(np.mean([c["snr"] for c in chosen])), 1),
                       "excluded_shouting": [c["ln"]["id"] for c in cands if c["shout"]],
                       "excluded_music_bleed": [c["ln"]["id"] for c in cands if c["snr"] < MIN_SNR_DB]}
    for spk in info:
        ms = [by_id[i] for i in spk["lines"]]
        names = [ln.get("character") for ln in ms if (ln.get("character") or "unknown") != "unknown"]
        spk["name"] = max(set(names), key=names.count) if names else f"unnamed {spk['speaker']}"
        spk["line_count"] = len(ms)
        # sample lines: the longest ones say the most about who this is
        spk["samples"] = [f"#{l['id']} {l['sub_text']}" for l in sorted(
            sorted(ms, key=lambda l: -l["target_w"])[:3], key=lambda l: l["place"])]
    lone = [ln for ln in everyone if not ln.get("speaker")]  # too short to compare with anyone
    if lone and trust:
        for ln in lone:
            ln["speaker"] = "Minor (too short)"
        info.append({"speaker": "Minor (too short)", "name": "Minor (too short)", "type": "minor speaker (own clips)",
                     "lines": [ln["id"] for ln in lone], "line_count": len(lone), "bank": None, "merged": [],
                     "seconds": round(sum(ln["place_end"] - ln["place"] for ln in lone), 2), "characters": [],
                     "note": "lines keep their own clip as voice", "samples": [f"#{ln['id']} {ln['sub_text']}" for ln in lone[:3]]})
    info = named + info
    dubbed = everyone
    write_json(cache_p, {"ident": ident + sep_key, "info": info, "disagreements": DISAGREEMENTS,
                         "embs": {i: [round(float(x), 5) for x in e] for i, e in LINE_EMBS.items()},
                         "lines": {ln["id"]: {k: ln[k] for k in ("speaker", "spk_ref_hash", "spk_bank") if k in ln}
                                   | ({"character": ln["character"], "character_confidence": "voice library"}
                                      if ln.get("character_confidence") == "voice library" else {})
                                   for ln in dubbed}})
    for spk in info:
        if (b := spk.get("bank")) and b.get("source") == "borrowed":
            spk["note"], spk["warning"] = "too little speech to copy: a matching voice", None
    for spk in info:
        b = spk.get("bank")
        log("spk", f"{spk['name']}: {spk['line_count']} lines, {spk['seconds']:.0f}s"
                   + (f" | bank {b['seconds']}s from {b['lines']} (SNR {b['snr_db']} dB)" if b else f" | {spk.get('note')}")
                   + (f" | merged {spk['merged']}" if spk["merged"] else ""))
    return info


LINE_EMBS: dict[int, np.ndarray] = {}  # WeSpeaker embedding of every dubbed line's own original voice
OWN_REF_S = 1.5  # a line with this much clean speech is its own speaker reference
SAME_VOICE_SIM = 0.6  # strict: another line or a saved voice is used only when it sounds this close to the line
NEAR_S = 60.0  # nearby lines (the same scene) for a short or noisy line's reference
NEAR_MAX_S = 6.0  # the nearby-lines reference stops growing here
NEAR_MIN_LINE_S = 1.0  # a nearby line must hold at least this much clean speech
VOICE_MIN_SIM = 0.3  # the dub vs the line's own original below this: retake with the own clip, then "Possible problem"
# v1.0.6: a noisy line (music / crowd as loud as the voice) that nothing else sounds like keeps its noisy own clip; a
# dub compared with that same noisy clip passes VOICE_MIN_SIM too easily (S02E04 #4: 0.44, a wrong voice), so it must
# match it as closely as two lines of one voice do, else it is retaken and then gets "Possible problem"
NOISY_OWN_MIN_SIM = SAME_VOICE_SIM


def unit(v) -> np.ndarray:
    v = np.asarray(v, dtype=np.float64)
    return v / (np.linalg.norm(v) + 1e-9)


def embed_files(items: list[dict], job: Path, sep_cli: str, tag: str) -> dict[str, np.ndarray]:
    """WeSpeaker embeddings of audio files ({"id", "path"}) in one subprocess; {} when it fails."""
    if not items:
        return {}
    tmp = TMP / f"emb_{tag}"
    tmp.mkdir(parents=True, exist_ok=True)
    (tmp / "items.json").write_text(json.dumps(items))
    r = subprocess.run([sep_python(sep_cli), str(job / "speaker_embed.py"), "--embed", str(tmp / "items.json"),
                        "--out", str(tmp / "embs.json"), "--device", EMB_DEVICE], capture_output=True, text=True)
    if r.returncode:
        log("spk", f"speaker embedding ({tag}) failed: {r.stderr.strip()[-200:]}")
        return {}
    return {str(k): np.array(v) for k, v in json.loads((tmp / "embs.json").read_text())["embs"].items() if v is not None}


def clean_s(ln: dict, vocals: np.ndarray, bg: np.ndarray) -> float:
    """Seconds of the line's own voice that are clean enough to copy (0 when music / noise covers it)."""
    a, b = int(ln["place"] * SR), int(ln["place_end"] * SR)
    if b <= a:
        return 0.0
    snr = 20 * np.log10(rms(vocals[a:b]) + 1e-9) - 20 * np.log10(rms(bg[a:b]) + 1e-9)
    return (b - a) / SR if snr >= MIN_SNR_DB else 0.0


def voice_refs(lines: list[dict], vocals: np.ndarray, bg: np.ndarray, res: Path, job: Path, sep_cli: str) -> dict:
    """Each line's speaker reference, never chosen by a name (names are labels):
    1. its own separated original voice when it holds >= OWN_REF_S of clean speech (as the emotion reference);
    2. a short or noisy line: its own clip + the nearest clean lines (+-NEAR_S) whose voice matches it >= SAME_VOICE_SIM;
    3. else the saved / locked voice of this clip that sounds most like it, only when it matches >= SAME_VOICE_SIM;
    4. else its own clip. A voice the user picked for the line (force_bank) is always kept.
    A line whose dub did not sound like its original with a reference keeps its own clip next time (voice_fallback.json).
    Sets ln["voice_ref"] (own / nearby / character / chosen) and spk_ref / spk_ref_hash / spk_bank. Returns counts."""
    fb_p = res / "voice_fallback.json"
    fallback = json.loads(fb_p.read_text()) if fb_p.exists() else {}
    dubbed = [l for l in lines if not l["skip"]]
    banks = sorted({l["spk_bank"] for l in dubbed if l.get("spk_bank") and (res / l["spk_bank"]).exists()
                    and not l["spk_bank"].startswith(("voices/nearby/", "voices/chosen/"))})
    be_p = res / "voices" / "bank_embs.json"
    known = json.loads(be_p.read_text()) if be_p.exists() else {}
    want = [b for b in banks if known.get(b, {}).get("hash") != file_hash(res / b)]
    got = embed_files([{"id": b, "path": str(res / b)} for b in want], job, sep_cli, "banks")
    for b in want:
        if b in got:
            known[b] = {"hash": file_hash(res / b), "emb": [round(float(x), 5) for x in got[b]]}
    if banks:
        write_json(be_p, {b: known[b] for b in banks if b in known})
    bank_emb = {b: unit(known[b]["emb"]) for b in banks if b in known}
    near_dir = res / "voices" / "nearby"
    near_dir.mkdir(parents=True, exist_ok=True)
    clean = {l["id"]: clean_s(l, vocals, bg) for l in dubbed}
    counts = {"own": 0, "nearby": 0, "character": 0, "chosen": 0}

    def own(ln: dict) -> None:
        for k in ("spk_ref", "spk_ref_hash", "spk_bank"):
            ln.pop(k, None)
        ln["voice_ref"] = "own"
        ln["ref_noisy"] = clean[ln["id"]] == 0 and ln["place_end"] > ln["place"]  # only its noisy own clip

    for ln in dubbed:
        ln.pop("ref_noisy", None)
        if ln.get("force_bank") and ln.get("spk_ref"):
            ln["voice_ref"] = "chosen"
        elif clean[ln["id"]] >= OWN_REF_S or (e := LINE_EMBS.get(ln["id"])) is None:
            own(ln)
        else:
            u = unit(e)
            near = sorted((m for m in dubbed if m is not ln and abs(m["place"] - ln["place"]) <= NEAR_S
                           and clean[m["id"]] >= NEAR_MIN_LINE_S and m["id"] in LINE_EMBS
                           and float(u @ unit(LINE_EMBS[m["id"]])) >= SAME_VOICE_SIM),
                          key=lambda m: abs(m["place"] - ln["place"]))
            pick, total = [], ln["place_end"] - ln["place"]
            for m in near:
                if total >= NEAR_MAX_S:
                    break
                pick.append(m)
                total += m["place_end"] - m["place"] + BANK_GAP_S
            # the saved voice that sounds most like this line (its name plays no part)
            bank = max(bank_emb, key=lambda b: float(u @ bank_emb[b]), default=None)
            if pick:
                import character_bank as cb  # noqa: PLC0415

                f = near_dir / f"{ln['id']}.wav"
                pieces = [vocals[int(x["place"] * SR) : int(x["place_end"] * SR)]
                          for x in sorted([ln, *pick], key=lambda x: x["place"])]
                save(f, cb.assemble_bank(pieces, SR))
                ln["spk_ref"], ln["spk_ref_hash"] = str(f), file_hash(f)
                ln["spk_bank"], ln["voice_ref"] = f"voices/nearby/{f.name}", "nearby"
                ln["voice_from"] = [m["id"] for m in pick]
            elif bank and float(u @ bank_emb[bank]) >= SAME_VOICE_SIM:
                f = res / bank
                ln["spk_ref"], ln["spk_ref_hash"], ln["spk_bank"], ln["voice_ref"] = str(f), file_hash(f), bank, "character"
            else:
                own(ln)
        if fallback.get(str(ln["id"])) and fallback[str(ln["id"])] == ln.get("spk_ref_hash") and ln["voice_ref"] != "chosen":
            own(ln)  # this reference already gave a dub that did not sound like the line
        counts[ln["voice_ref"]] += 1
    log("spk", "voice references: " + ", ".join(f"{v} {k}" for k, v in counts.items() if v))
    return counts


def own_voice_sims(ms: list[dict], metas: dict[int, dict], vocals: np.ndarray, res: Path, job: Path,
                   sep_cli: str, tag: str) -> None:
    """metas[id]["own_sim"]: how alike the dub and the line's own original voice sound (new takes only)."""
    tmp = TMP / f"own_{tag}"
    tmp.mkdir(parents=True, exist_ok=True)
    items = []
    for ln in ms:
        w, m = res / "lines" / f"{ln['id']}.wav", metas.get(ln["id"]) or {}
        if ln["skip"] or not w.exists() or m.get("cached") or m.get("failed"):
            continue
        o = tmp / f"o{ln['id']}.wav"
        save(o, vocals[int(ln["place"] * SR) : int(ln["place_end"] * SR)])
        items += [{"id": f"o{ln['id']}", "path": str(o)}, {"id": f"d{ln['id']}", "path": str(w)}]
    E = embed_files(items, job, sep_cli, f"own_{tag}")
    for ln in ms:
        o, d = E.get(f"o{ln['id']}"), E.get(f"d{ln['id']}")
        if o is not None and d is not None and ln["id"] in metas:
            metas[ln["id"]]["own_sim"] = round(float(unit(o) @ unit(d)), 3)


# ---------------------------------------------------------------- TTS
class TTS:
    def __init__(self, indextts_dir: Path, model_dir: Path):
        sys.path.insert(0, str(indextts_dir))
        import torch  # noqa: PLC0415
        from indextts.infer_v2 import IndexTTS2  # noqa: PLC0415

        # native bf16 needs Ampere or newer (A100, L4): compute capability 8.0+. Not
        # torch.cuda.is_bf16_supported(), which also says yes to slow emulation on a T4.
        cap = torch.cuda.get_device_capability(0) if torch.cuda.is_available() else (0, 0)
        self.precision = "bf16" if cap[0] >= 8 else "fp16" if cap[0] else "fp32 (CPU)"
        if cap[0] >= 8:
            torch.backends.cuda.matmul.allow_tf32 = True
        kw = dict(cfg_path=str(model_dir / "config.yaml"), model_dir=str(model_dir),
                  use_fp16=self.precision == "fp16", use_cuda_kernel=False, use_deepspeed=False)
        log("tts", f"torch {torch.__version__}, cuda available: {torch.cuda.is_available()}")
        try:  # helper weights (w2v-bert, codec, CAMPPlus, BigVGAN): download apart from load
            from indextts.utils.model_download import ensure_models_available  # noqa: PLC0415

            t = time.time()
            aux = ensure_models_available(str(model_dir))
            DOWNLOADS["tts_helper_weights"] = round(time.time() - t, 1)
            extra = {"aux_paths": aux, "use_qwen_emo": False}
        except ImportError:
            extra = {"use_qwen_emo": False}
        with Timer("tts_load"):
            try:  # emotion comes from audio, so skip the Qwen text-emotion model (saves VRAM)
                self.model = IndexTTS2(**kw, **extra)
            except TypeError:
                self.model = IndexTTS2(**kw)
        if self.precision == "bf16":
            # IndexTTS2 only offers fp16; its inference autocasts to model.dtype, so full-
            # precision weights + a bf16 autocast give bf16 without touching its code
            self.model.dtype = torch.bfloat16
        self.torch = torch
        dev = str(getattr(self.model, "device", "unknown"))
        GPU.update(name=torch.cuda.get_device_name(0) if cap[0] else "CPU", precision=self.precision)
        if cap[0] and dev.startswith("cuda"):
            gb = torch.cuda.memory_allocated() / 1e9
            DEVICES["tts"] = f"GPU {GPU['name']} ({dev}, {self.precision}, {gb:.1f} GB VRAM used)"
        else:
            DEVICES["tts"] = f"CPU ({dev}) — WARNING: this will be extremely slow"
        log("tts", f"GPU: {GPU['name']}  precision: {self.precision}  ({DEVICES['tts']})")

    def generate(self, spk: Path, emo: Path, text: str, out: Path, target_s: float, steps: int | None = None,
                 **gen) -> None:
        """steps and num_beams come from VOICE_SETTINGS; only the speed benchmark overrides them."""
        bench = steps is not None or bool(gen)
        steps = VOICE_SETTINGS["steps"] if steps is None else steps
        gen = {"num_beams": VOICE_SETTINGS["num_beams"], **gen}
        max_tokens = int(min(1500, max(300, target_s * TOKENS_PER_SEC * 3)))
        cfm = self.model.s2mel.models["cfm"] if steps != 25 else None
        if cfm is not None:  # diffusion steps are hard-coded to 25 in infer_v2
            orig = cfm.inference
            cfm.inference = lambda mu, lens, prompt, style, f0, n, **k: orig(mu, lens, prompt, style, f0, steps, **k)
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf):
                self._infer(
                    spk_audio_prompt=str(spk),  # timbre: the speaker's voice bank (or the line itself)
                    emo_audio_prompt=str(emo),  # emotion: always this line's own original clip
                    emo_alpha=VOICE_SETTINGS["emo_alpha"],
                    text=text,
                    output_path=str(out),
                    verbose=False,
                    max_mel_tokens=max_tokens,
                    **gen,
                )
        finally:
            if cfm is not None:
                del cfm.inference  # drop the instance attribute -> class method again
        if not bench:
            for k, v in re.findall(r">> (gpt_gen|gpt_forward|s2mel|bigvgan)_time: ([0-9.]+)", buf.getvalue()):
                TTS_STAGES[k] = TTS_STAGES.get(k, 0.0) + float(v)


def _tts_infer(self, **kw):
    try:
        return self.model.infer(**kw)
    except (RuntimeError, TypeError, NotImplementedError) as e:
        if self.precision != "bf16" or "out of memory" in str(e).lower():
            raise
        log("tts", f"bf16 failed ({type(e).__name__}: {str(e)[:120]}); switching to fp16")
        self.precision = GPU["precision"] = "fp16 (bf16 failed)"
        self.model.dtype = self.torch.float16
        return self.model.infer(**kw)


TTS._infer = _tts_infer


def trim_silence(src: Path, dst: Path) -> None:
    """Leading/trailing silence below -45 dBFS; 30 ms are kept before the voice and 100 ms
    after it, so a word's decay is never trimmed."""
    lead = "silenceremove=start_periods=1:start_threshold=-45dB:start_silence=0.03"
    tail = "silenceremove=start_periods=1:start_threshold=-45dB:start_silence=0.10"
    ffmpeg("-i", str(src), "-af", f"{lead},areverse,{tail},areverse", "-ar", str(SR), "-ac", "2", str(dst))


def atempo(src: Path, dst: Path, tempo: float) -> None:
    if abs(tempo - 1.0) < 1e-3:
        shutil.copy2(src, dst)
    else:
        ffmpeg("-i", str(src), "-af", f"atempo={tempo:.4f}", "-ar", str(SR), "-ac", "2", str(dst))


def ref_window(ln: dict, n_samples: int) -> tuple[int, int]:
    """Emotion reference = the Japanese voiced span (+pad). If that is short, widen to
    the subtitle slot so there is enough audio."""
    place, place_end, start, end = ln.get("emo_ref_window") or (ln["place"], ln["place_end"], ln["start"], ln["end"])
    pad = 0.4 if ln.get("emo_wide") else REF_PAD  # "wrong emotion" fix: more of the original delivery
    a, b = place - pad, place_end + pad
    if b - a < SHORT_REF_S or ln.get("emo_wide"):
        a, b = min(a, start - pad), max(b, end + pad)
    return max(0, int(round(a * SR))), min(n_samples, int(round(b * SR)))


def take_fix(ln: dict) -> dict:
    """The app's per-line fixes that change the take (empty for every other line: their keys stay the same)."""
    return {k: ln[k] for k in TAKE_KEYS if ln.get(k) is not None}


def seed_all(seed: int) -> None:
    import random  # noqa: PLC0415

    random.seed(seed)
    np.random.seed(seed % 2**32)
    try:
        import torch  # noqa: PLC0415

        torch.manual_seed(seed)
        torch.cuda.manual_seed_all(seed)
    except Exception:  # noqa: BLE001 - no torch (remix-only)
        pass


def tts_text(ln: dict) -> str:
    return ln.get("tts_text") or ln["dub_text"]


def word_budget(target: float) -> str:
    return f"{max(1, int(target * MIN_WPS))}-{max(1, round(target * MAX_WPS))} words"


def line_key(ln: dict, ref: tuple[int, int], sep_key: str) -> str:
    """Hash of everything that determines the generated audio for a line.
    The line id only names the cache file; it is NOT part of the identity, so a
    renumbered or edited line never reuses another line's audio."""
    ident = {
        "v": CACHE_VERSION,
        "tts_text": tts_text(ln),
        "target": [round(ln["place"], 3), round(ln["place_end"], 3), round(ln.get("runon", 0), 3)],
        "emo_ref_samples": list(ref),  # exact emotion reference window cut from the vocals
        "spk_ref": ln.get("spk_ref_hash", "own"),  # speaker voice bank content (or the line's own clip)
        "vocals": sep_key,  # which audio + separation model the references came from
        "voice": VOICE_SETTINGS,
    }
    if fix := take_fix(ln):
        ident["take"] = fix  # only for fixed lines: every other line keeps its cache key
    return hashlib.sha1(json.dumps(ident, sort_keys=True, ensure_ascii=False).encode()).hexdigest()[:16]


def fit_error(gen: float, lo: float, hi: float) -> float:
    """How far a take is outside what stretching can fix to land in [lo, hi] (0 = fixable). An empty take
    (0 s: TTS made no sound) is infinitely far."""
    if not gen or gen <= 0 or not math.isfinite(gen) or hi <= 0:
        return math.inf
    return max(0.0, gen / (hi * TEMPO_MAX) - 1, (lo * TEMPO_MIN) / gen - 1)


RETRY_SEED = 7919  # the one retry of a failed line uses another seed
FAILED_WORDS = "Couldn't dub this line"


def bad_audio(path: Path) -> str | None:
    """Why a generated line can't be used (missing, empty, silent, NaN), or None."""
    try:
        if not path.exists() or path.stat().st_size < 100:
            return "no audio file"
        x = load(path)
    except Exception as e:  # noqa: BLE001
        return f"unreadable audio ({type(e).__name__})"
    if x.size == 0 or len(x) < SR * 0.05:
        return "empty audio"
    if not np.all(np.isfinite(x)):
        return "audio with NaN values"
    if float(np.sqrt(np.mean(np.square(x, dtype=np.float64)))) < 1e-4:
        return "silent audio"
    return None


def optional(what: str, fn, default, *a, **k):
    """A check that improves the dub but must never stop it."""
    try:
        return fn(*a, **k)
    except Exception as e:  # noqa: BLE001
        log("check", f"{what} skipped for this chunk ({type(e).__name__}: {str(e)[:150]})")
        return default


def process_line(tts_factory, ln: dict, vocals: np.ndarray, res: Path, sep_key: str) -> dict:
    """One line, never fatal: any error or an empty / silent / NaN result is retried once with another seed;
    then the line keeps its original audio and is marked "Couldn't dub this line" (Fixes), and the job goes on."""
    why = ""
    for retry in (False, True):
        try:
            meta = _process_line(tts_factory, ln, vocals, res, sep_key, RETRY_SEED if retry else None)
            if meta.get("skipped"):
                return meta
            if not (bad := bad_audio(res / "lines" / f"{ln['id']}.wav")):
                return meta
            why = bad
        except Exception as e:  # noqa: BLE001 - a single line must never fail the job
            why = f"{type(e).__name__}: {str(e)[:160]}"
        log(f"{ln['id']:>3}", f"  WARNING: generation failed ({why})" + ("; trying once more with another seed" if not retry else ""))
    (res / "lines" / f"{ln['id']}.json").unlink(missing_ok=True)
    (res / "lines" / f"{ln['id']}.wav").unlink(missing_ok=True)
    log(f"{ln['id']:>3}", f"  {FAILED_WORDS}: the original audio is kept")
    return {"id": ln["id"], "skipped": True, "failed": True, "fail_reason": why,
            "warnings": [f"{FAILED_WORDS}: {why}"]}


def _process_line(tts_factory, ln: dict, vocals: np.ndarray, res: Path, sep_key: str, seed: int | None = None) -> dict:
    lid, target = ln["id"], max(0.3, ln["target_w"])
    lo = max(0.2, target - END_TOL_S)  # acceptable English length window:
    hi = target + max(END_TOL_S, ln.get("runon", 0.0))  # +-100 ms, or up to +150 ms run-on into free space
    out_wav, out_meta = res / "lines" / f"{lid}.wav", res / "lines" / f"{lid}.json"
    a, b = ref_window(ln, len(vocals))
    key = line_key(ln, (a, b), sep_key)
    if out_wav.exists() and out_meta.exists() and seed is None:
        meta = json.loads(out_meta.read_text())
        if meta.get("key") == key:
            log(f"{lid:>3}", "cached")
            meta["cached"] = True
            return meta
        if REMIX_ONLY:  # no GPU: use the line as it was generated
            log(f"{lid:>3}", "WARNING: text/voice changed since this line was generated; --remix-only reuses it as is")
            meta["cached"], meta["stale"] = True, True
            return meta
        log(f"{lid:>3}", "cache entry is for different text/timing/settings -> regenerating")

    tmp = TMP
    tmp.mkdir(exist_ok=True)
    emo = res / "refs" / f"{lid}.wav"
    save(emo, vocals[a:b])
    spk = Path(ln["spk_ref"]) if ln.get("spk_ref") else emo
    ref_len = (b - a) / SR
    warnings = []
    if spk == emo and ref_len < SHORT_REF_S:
        warnings.append(f"short reference ({ref_len:.2f}s) and no speaker bank: timbre may be weak")

    tts = tts_factory()
    text = tts_text(ln)
    best: tuple[float, float, Path] | None = None  # (fit_error, gen_len, path)
    gen_time = 0.0
    for attempt in range(VOICE_SETTINGS["takes"]):  # retake once if stretching can't fix it
        raw, trimmed = tmp / f"{lid}_raw{attempt}.wav", tmp / f"{lid}_trim{attempt}.wav"
        t = time.time()
        if ln.get("take_seed") is not None or seed is not None:
            seed_all(int(ln.get("take_seed") or 0) + (seed or 0) + attempt)
        tts.generate(spk, emo, text, raw, target)
        dt = time.time() - t
        gen_time += dt
        trim_silence(raw, trimmed)
        g = dur_of(trimmed) if trimmed.exists() else 0.0
        err = fit_error(g, lo, hi)
        log(f"{lid:>3}", f"take {attempt + 1}: {g:.2f}s for {target:.2f}s of Japanese speech ({dt:.1f}s on GPU)  \"{text}\"")
        if best is None or err < best[0]:
            best = (err, g, trimmed)
        if err <= 0.10:
            break
    TIMINGS["tts_generate"] = TIMINGS.get("tts_generate", 0.0) + gen_time
    _, gen_len, trimmed = best
    if not gen_len or gen_len <= 0 or not math.isfinite(gen_len):
        raise ValueError("the voice model made no sound")

    # stretch only as far as needed to land inside [lo, hi]; speed-up capped at TEMPO_MAX
    tempo = 1.0
    if gen_len > hi:
        tempo = min(TEMPO_MAX, gen_len / max(target, hi - 0.03))  # aim 30 ms inside: atempo is not exact
    elif gen_len < lo:
        tempo = max(TEMPO_MIN, gen_len / min(target, lo + 0.03))
    out_meta.unlink(missing_ok=True)  # the .json is written last: it marks the .wav as complete
    atempo(trimmed, out_wav, tempo)
    final_len = dur_of(out_wav)
    end_err = final_len - target
    needs_rewrite = None
    if final_len > hi * (1 + REWRITE_TOL) or final_len < lo * (1 - REWRITE_TOL):
        needs_rewrite = {"problem": "too long" if final_len > hi else "too short", "target_s": round(target, 2),
                         "got_s": round(final_len, 2), "suggest": word_budget(target)}
        warnings.append(f"needs rewrite: {needs_rewrite['problem']} ({final_len:.2f}s vs {target:.2f}s even at {tempo:.2f}x)")
    elif final_len > hi + 0.005 or final_len < lo - 0.005:
        warnings.append(f"ends {end_err * 1000:+.0f} ms from the Japanese end")

    meta = {"id": lid, "key": key, "speaker": ln.get("speaker"), "spk_ref": "bank" if spk != emo else "own clip",
            "voice_ref": ln.get("voice_ref") or ("own" if spk == emo else "character"),
            "ref_noisy": bool(ln.get("ref_noisy")) or None,
            "ref_len": round(ref_len, 3), "gen_len": round(gen_len, 3), "target_len": round(target, 3),
            "runon_allowed_ms": round(ln.get("runon", 0.0) * 1000), "stretch": round(tempo, 3),
            "final_len": round(final_len, 3), "end_error_ms": round(end_err * 1000), "needs_rewrite": needs_rewrite,
            "takes": attempt + 1, "gen_seconds": round(gen_time, 2), "warnings": warnings}
    out_meta.write_text(json.dumps(meta, indent=2))
    for w in warnings:
        log(f"{lid:>3}", f"  WARNING: {w}")
    return meta


# ---------------------------------------------------------------- automatic retakes
RETAKE_SEEDS = (104729, 1299709)  # up to 2 more takes of a clearly failing line, each with another seed
RETAKE_SHARE = 0.15  # at most this share of a job's dubbed lines get retakes (pre-flight: preflight.RETAKE_*)
WRONG_WORDS = 0.4  # Whisper heard under 40 % of the line's words
FAR_OFF = 0.30  # the finished take is still 30 % outside its time window
RETAKE_ROOM_S = 0.4  # a timing retake may borrow this much more of the free time after the line


def _norm_words(t: str | None) -> list[str]:
    return re.findall(r"[a-z0-9']+", (t or "").lower().replace("\u2019", "'"))


def word_match(text: str, heard: str | None) -> float:
    """Share of the line's words Whisper heard, in order (1.0 = all)."""
    a, b = _norm_words(text), _norm_words(heard)
    if not a:
        return 1.0
    return sum(x.size for x in SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks()) / len(a)


def _window(meta: dict) -> tuple[float, float]:
    t = float(meta.get("target_len") or 0)
    return max(0.2, t - END_TOL_S), t + max(END_TOL_S, (meta.get("runon_allowed_ms") or 0) / 1000)


def take_problems(meta: dict, heard: str | None, text: str) -> list[str]:
    """The per-line checks a take clearly fails: no_voice, wrong_words (Whisper), length (far off its window),
    weak_voice_match (the dub does not sound like the line's own original voice)."""
    if meta.get("failed") or (meta.get("skipped") and not meta.get("final_len")):
        return ["no_voice"]
    out = []
    least = NOISY_OWN_MIN_SIM if meta.get("ref_noisy") else VOICE_MIN_SIM
    if isinstance(meta.get("own_sim"), (int, float)) and meta["own_sim"] < least:
        out.append("weak_voice_match")
    if heard is not None and len(_norm_words(text)) >= 3 and word_match(text, heard) < WRONG_WORDS:
        out.append("wrong_words")
    g = meta.get("final_len")
    lo, hi = _window(meta)
    if g and meta.get("target_len") and (g > hi * (1 + FAR_OFF) or g < lo * (1 - FAR_OFF)):
        out.append("length")
    return out


def take_score(meta: dict, heard: str | None, text: str) -> float:
    """Lower is better: words Whisper missed (counted double) plus how far the length is outside its window."""
    if take_problems(meta, heard, text) == ["no_voice"]:
        return math.inf
    miss = 0.0 if heard is None else 1.0 - word_match(text, heard)
    g, (lo, hi) = float(meta.get("final_len") or 0), _window(meta)
    off = max(0.0, g / hi - 1, lo / g - 1) if g > 0 and hi > 0 else 1.0
    voice = 1.0 if "weak_voice_match" in take_problems(meta, heard, text) else 0.0
    return 2 * miss + off + voice


def retake_lines(ms: list[dict], metas: dict[int, dict], res: Path, job: Path, sep_cli: str, vocals: np.ndarray,
                 sep_key: str, tts_factory, budget: int) -> list[int]:
    """Automatic retakes after TTS: lines that clearly fail a check get up to 2 more takes with another seed (a
    timing problem also gets more of the free time after it); the best-scoring take is kept. Never a silent or empty
    take. At most `budget` lines. Every line still failing a check gets `checks_failed`. Returns the retaken ids."""
    cand = [l for l in ms if not l["skip"] and (m := metas.get(l["id"])) and not m.get("cached")]
    if not cand:
        return []
    optional("voice check", own_voice_sims, None, cand, metas, vocals, res, job, sep_cli, "first")
    path = lambda l: res / "lines" / f"{l['id']}.wav"  # noqa: E731
    asr_ok = not ASR.failed
    heard = asr([{"id": str(l["id"]), "path": str(path(l))} for l in cand if not metas[l["id"]].get("failed")],
                res, job, sep_cli, "retake") if asr_ok else {}
    hear = lambda l, h: h.get(str(l["id"])) if h else None  # noqa: E731
    bad = {l["id"]: p for l in cand if (p := take_problems(metas[l["id"]], hear(l, heard), tts_text(l)))}
    by_id = {l["id"]: l for l in cand}
    order = sorted(bad, key=lambda i: (bad[i] != ["no_voice"], -take_score(metas[i], hear(by_id[i], heard), tts_text(by_id[i]))))
    done: list[int] = []
    for i in order[: max(0, budget)]:
        l, text = by_id[i], tts_text(by_id[i])
        best, best_h = metas[i], hear(l, heard)
        best_s = take_score(best, best_h, text)
        wav, js = path(l), res / "lines" / f"{i}.json"
        keep_w, keep_j = TMP / f"{i}_best.wav", TMP / f"{i}_best.json"
        TMP.mkdir(exist_ok=True)
        old = l.get("runon", 0.0)
        if "weak_voice_match" in bad[i] and l.get("voice_ref") not in ("own", "chosen"):
            fb_p = res / "voice_fallback.json"  # this reference did not sound like the line: its own clip from now on
            fb = json.loads(fb_p.read_text()) if fb_p.exists() else {}
            write_json(fb_p, {**fb, str(i): l.get("spk_ref_hash")})
            for k in ("spk_ref", "spk_ref_hash", "spk_bank"):
                l.pop(k, None)
            l["voice_ref"] = "own"
            log(f"{i:>3}", "  the dub didn't sound like the line: retake with its own clip as the voice")
        key = line_key(l, ref_window(l, len(vocals)), sep_key)
        tries = 0
        for seed in RETAKE_SEEDS:
            tries += 1
            for a, b in ((wav, keep_w), (js, keep_j)):
                if a.exists():
                    shutil.move(str(a), str(b))
            longer = "length" in bad[i] and float(best.get("final_len") or 0) > float(best.get("target_len") or 0)
            if longer or "no_voice" in bad[i]:
                l["runon"] = round(max(old, min(float(l.get("free_after", old)), old + RETAKE_ROOM_S)), 3)
            try:
                with Timer("retake"):
                    m = _process_line(tts_factory, l, vocals, res, sep_key, seed)
            except Exception as e:  # noqa: BLE001 - a retake may fail; the earlier take stays
                log(f"{i:>3}", f"  retake failed ({type(e).__name__}: {str(e)[:120]})")
                m = None
            finally:
                l["runon"] = old
            h = None
            if m is not None and not bad_audio(wav):
                h = hear(l, asr([{"id": str(i), "path": str(wav)}], res, job, sep_cli, "retake")) if asr_ok else None
                if "weak_voice_match" in bad[i]:
                    one = {i: m}
                    optional("voice check", own_voice_sims, None, [l], one, vocals, res, job, sep_cli, f"r{i}_{tries}")
                sc = take_score(m, h, text)
            else:
                sc = math.inf
            if sc < best_s:
                best, best_h, best_s = m, h, sc
                keep_w.unlink(missing_ok=True)
                keep_j.unlink(missing_ok=True)
            else:  # the earlier take stays (or nothing, for a line that never had a voice)
                wav.unlink(missing_ok=True)
                js.unlink(missing_ok=True)
                for a, b in ((keep_w, wav), (keep_j, js)):
                    if a.exists():
                        shutil.move(str(a), str(b))
            if not take_problems(best, best_h, text):
                break
        left = take_problems(best, best_h, text)
        best = {**best, "retakes": tries, "retake_for": bad[i], "checks_failed": left}
        if not best.get("failed"):
            best["key"] = key  # the next run finds the kept take under the line's own key
            js.write_text(json.dumps(best, indent=2))
        metas[i] = best
        done.append(i)
        log(f"{i:>3}", f"  retake: {', '.join(bad[i])} -> " + (f"still {', '.join(left)}" if left else "fixed")
                       + f" after {tries} more take(s)")
    for i, p in bad.items():
        if i not in done:
            metas[i] = {**metas[i], "checks_failed": p}
    return done


def find_bleed(lines: list[dict], bg: np.ndarray, res: Path, job: Path, sep_cli: str) -> list[int]:
    """Japanese heard under the dub: the background stem still holds speech inside a dubbed line's Japanese span
    (separation bleed). Those lines get `duck_extra` (build_mix lowers the original more there)."""
    probs = speech_probs(bg, res, job, sep_cli)
    return bleed_ids(lines, probs, 512 / 16000)


def bleed_ids(lines: list[dict], probs: np.ndarray, hop_s: float) -> list[int]:
    out = []
    for ln in lines:
        if ln["skip"]:
            continue
        a, b = int(ln["place"] / hop_s), int(ln["place_end"] / hop_s)
        seg = probs[a:b]
        if len(seg) and float((seg > 0.5).mean()) >= BLEED_SHARE:
            out.append(ln["id"])
    return out


# ---------------------------------------------------------------- automatic name check
class ASR:
    """Whisper in one long-lived process (Colab's system Python), loaded once per session."""

    proc: subprocess.Popen | None = None
    failed = False

    @classmethod
    def ask(cls, items: list[dict], job: Path, sep_cli: str) -> dict[str, str]:
        if cls.failed or not items:
            return {}
        try:
            if cls.proc is None:
                err = (TMP / "asr.log").open("w")
                cls.proc = subprocess.Popen([sep_python(sep_cli), "-u", str(job / "asr.py"), "--serve"], text=True,
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err)
                hello = cls._read()
                TIMINGS["whisper_load"] = TIMINGS.get("whisper_load", 0.0) + hello["load_seconds"]
                if hello["download_seconds"] > 1:
                    DOWNLOADS["whisper"] = hello["download_seconds"]
                DEVICES["name_check_asr"] = f"{hello['device']} (whisper {hello['model']})"
            cls.proc.stdin.write(json.dumps(items) + "\n")
            cls.proc.stdin.flush()
            return cls._read()["text"]
        except Exception as e:  # noqa: BLE001 - the dub must go on without the spoken checks
            cls.failed = True
            cls.close()
            tail = (TMP / "asr.log").read_text(errors="ignore")[-300:]
            log("names", f"Whisper unavailable ({type(e).__name__}: {tail.strip()}); spoken checks are skipped")
            return {}

    @classmethod
    def _read(cls) -> dict:
        while line := cls.proc.stdout.readline():
            if line.startswith("@@"):  # anything else a library prints is not ours
                return json.loads(line[2:])
        raise RuntimeError("Whisper process ended")

    @classmethod
    def close(cls) -> None:
        if cls.proc:
            cls.proc.kill()
            cls.proc = None


def asr(items: list[dict], res: Path, job: Path, sep_cli: str, tag: str) -> dict[str, str]:
    """Whisper on generated audio: {id: text}."""
    return ASR.ask(items, job, sep_cli)


def verify_names(lines: list[dict], glossary: dict, res: Path, job: Path, sep_cli: str, vocals: np.ndarray,
                 sep_key: str, tts_factory, metas: dict[int, dict]) -> dict:
    """For names not yet verified for this series: does Whisper hear them in the
    generated lines? If not, try rule-based respellings (no hyphens/spaces) on one
    line, keep the first one Whisper hears correctly, and regenerate the affected
    lines with it. Returns glossary updates (merged on the Mac by assemble)."""
    import names_check as nc  # noqa: PLC0415

    pending = [n for n, e in glossary.items() if e.get("status") == "unverified"]
    with_name = {n: [l for l in lines if not l["skip"] and n in (l.get("names") or [])] for n in pending}
    with_name = {n: ls for n, ls in with_name.items() if ls}
    if not with_name:
        return {}
    updates: dict[str, dict] = {}
    with Timer("name_check"):
        uniq = {l["id"]: l for ls in with_name.values() for l in ls}
        heard = asr([{"id": str(i), "path": str(res / "lines" / f"{i}.wav")} for i in uniq], res, job, sep_cli, "lines")
        if not heard:
            return {}
        for name, ls in with_name.items():
            checks = [nc.heard_ok(name, heard.get(str(l["id"]), "")) for l in ls]
            if all(ok for ok, _ in checks):
                updates[name] = {"tts": name, "status": "ok", "heard": checks[0][1]}
                log("names", f"{name}: heard correctly ('{checks[0][1]}')")
                continue
            misheard = next(w for ok, w in checks if not ok)
            cands = nc.respellings(name)
            log("names", f"{name}: Whisper heard '{misheard}' -> trying {cands}")
            host = next(l for l, (ok, _) in zip(ls, checks) if not ok)
            a, b = ref_window(host, len(vocals))
            emo = res / "refs" / f"{host['id']}.wav"
            spk = Path(host["spk_ref"]) if host.get("spk_ref") else emo
            tdir = res / "names_test"
            tdir.mkdir(exist_ok=True)
            items = []
            for k, c in enumerate(cands, 1):
                text = tts_text(host).replace(name, c)
                raw, wav = TMP / f"nt_{name}_{k}.wav", tdir / f"{name}_{k}_{c}.wav"
                tts_factory().generate(spk, emo, text, raw, host["target_w"])
                trim_silence(raw, wav)
                items.append({"id": c, "path": str(wav)})
            heard_c = asr(items, res, job, sep_cli, f"cand_{name}")
            pick = next((c for c in cands if nc.heard_ok(name, heard_c.get(c, ""))[0]), None)
            tried = {c: heard_c.get(c, "") for c in cands}
            if not pick:
                updates[name] = {"tts": name, "status": "unfixed", "heard": misheard, "tried": tried}
                log("names", f"{name}: no respelling was heard correctly; keeping '{name}'")
                continue
            updates[name] = {"tts": pick, "status": "respelled", "heard": misheard, "tried": tried}
            log("names", f"{name}: using TTS spelling '{pick}' -> regenerating lines {[l['id'] for l in ls]}")
            for l in ls:
                l["tts_text"] = tts_text(l).replace(name, pick)
                metas[l["id"]] = process_line(tts_factory, l, vocals, res, sep_key)
                l.setdefault("spell", {})[name] = pick
                metas[l["id"]]["name_fix"] = f"{name} -> {pick}"
    return updates


def retry_names(lines: list[dict], glossary: dict, res: Path, job: Path, sep_cli: str, vocals: np.ndarray,
                tts_factory) -> dict:
    """Names Whisper hears correctly in under 70 % of lines (prepare sets "retry"): before
    any line is generated, test new respellings (no hyphens/spaces) on up to 3 of the
    name's longest lines and keep the spelling with the best pass rate (the rule prepare
    uses). Every chunk then speaks the chosen spelling, so a line is only generated again
    if its text changed. Returns glossary updates (merged on the Mac by assemble)."""
    import names_check as nc  # noqa: PLC0415

    todo = {n: e for n, e in glossary.items() if e.get("retry") and not e.get("retry_done")}
    if not todo:
        return {}
    updates: dict[str, dict] = {}
    tdir = res / "names_test"
    tdir.mkdir(exist_ok=True)
    TMP.mkdir(exist_ok=True)
    with Timer("name_check"):
        for name, e in todo.items():
            cur = e.get("tts") or name
            votes = {s: list(v) for s, v in (e.get("votes") or {}).items()}
            ls = [l for l in lines if not l["skip"] and name in (l.get("names") or [])]
            cands = nc.variants(name, exclude=votes)
            if not ls or not cands:
                updates[name] = {**e, "retry": False, "retry_done": True}
                continue
            hosts = sorted(ls, key=lambda l: -l["target_w"])[:3]  # the longest lines are the clearest test
            log("names", f"{name}: heard correctly {votes.get(cur, [0, 0])[0]}/{votes.get(cur, [0, 0])[1]} times as "
                         f"'{cur}' -> testing {cands} on lines {[h['id'] for h in hosts]}")
            items = []
            for h in hosts:
                a, b = ref_window(h, len(vocals))
                emo = res / "refs" / f"{h['id']}.wav"
                if not emo.exists():
                    save(emo, vocals[a:b])
                spk = Path(h["spk_ref"]) if h.get("spk_ref") else emo
                for c in cands:
                    text = re.sub(rf"\b{re.escape(cur)}", c, tts_text(h))
                    raw, wav = TMP / f"nt_{name}_{h['id']}_{c}.wav", tdir / f"{name}_{h['id']}_{c}.wav"
                    tts_factory().generate(spk, emo, text, raw, h["target_w"])
                    trim_silence(raw, wav)
                    items.append({"id": f"{h['id']}__{c}", "path": str(wav)})
            heard = asr(items, res, job, sep_cli, f"retry_{name}") or {}
            new: dict[str, list[int]] = {}
            for it in items:
                c = it["id"].split("__", 1)[1]
                ok, w = nc.heard_ok(name, heard.get(it["id"], ""))
                v = new.setdefault(c, [0, 0])
                v[0], v[1] = v[0] + int(ok), v[1] + 1
                log("names", f"  {c:14} line {it['id'].split('__')[0]:>3}: {'ok' if ok else 'misheard'} ('{w}')")
            for c, v in new.items():
                old = votes.get(c, [0, 0])
                votes[c] = [old[0] + v[0], old[1] + v[1]]
            pick = nc.best_spelling(votes, cur)
            log("names", f"{name}: keeping '{pick}'" + (f" (was '{cur}'): lines {[l['id'] for l in ls]} use it" if pick != cur else ""))
            updates[name] = {**e, "tts": pick, "status": "ok" if pick == name else "respelled", "votes": votes,
                             "new_tests": new, "retry": False, "retry_done": True}
    return updates


def check_endings(lines: list[dict], res: Path, job: Path, sep_cli: str, metas: dict[int, dict], use_asr: bool) -> int:
    """A line counts as cut only if its audio ends loud AND Whisper misses its last word.
    The result is stored with the line (metas[id]["ending"]), so it is checked once per
    generated take. Returns the number of cut lines found."""
    import placement as pl  # noqa: PLC0415

    todo = []
    for ln in lines:
        m = metas.get(ln["id"], {})
        p = res / "lines" / f"{ln['id']}.wav"
        if ln["skip"] or m.get("skipped") or not p.exists() or m.get("ending", {}).get("key") == m.get("key"):
            continue
        if not pl.ends_loud(load(p), SR):
            m["ending"] = {"key": m.get("key"), "loud": False, "cut": False}
        elif use_asr:
            todo.append(ln)
    if todo:
        with Timer("ending_check"):
            heard = asr([{"id": str(l["id"]), "path": str(res / "lines" / f"{l['id']}.wav")} for l in todo],
                        res, job, sep_cli, "endings") or {}
        for ln in todo:
            m, h = metas[ln["id"]], heard.get(str(ln["id"]))
            if h is None:
                continue
            m["ending"] = {"key": m.get("key"), "loud": True, "heard": h, "cut": not (pl.last_word_heard(tts_text(ln), h) or pl.last_word_heard(ln["dub_text"], h))}
            if m["ending"]["cut"]:
                log(f"{ln['id']:>3}", f"TTS stopped mid-word? \"{tts_text(ln)}\" -> Whisper: \"{h}\"")
    for ln in lines:  # keep the verdict with the cached line
        m, p = metas.get(ln["id"], {}), res / "lines" / f"{ln['id']}.json"
        if "ending" in m and p.exists():
            d = json.loads(p.read_text())
            if d.get("ending") != m["ending"]:
                p.write_text(json.dumps({**d, "ending": m["ending"]}, indent=2))
    return sum(1 for ln in lines if metas.get(ln["id"], {}).get("ending", {}).get("cut"))


# ---------------------------------------------------------------- stammer check
def verify_stammers(lines: list[dict], meta: dict, res: Path, job: Path, sep_cli: str, vocals: np.ndarray,
                    sep_key: str, tts_factory, metas: dict[int, dict]) -> tuple[list[dict], dict]:
    """Whisper check of every stammered line ("Th-There" must not come out as "Thursday").
    Misheard -> next spoken form: "Th... there" -> "There, there" -> "There"."""
    import tts_text as tt  # noqa: PLC0415

    names = list(meta.get("glossary") or {})
    todo = {l["id"]: l for l in lines if not l["skip"] and tt.stammers(l["dub_text"])
            and not metas[l["id"]].get("stammer_ok")}
    out = {i: {"id": i, "dub_text": l["dub_text"], "ok": False, "tried": []} for i, l in todo.items()}
    forms = dict(meta.get("stammers") or {})
    good: dict[str, str] = {}
    cur = {i: {t.lower(): forms.get(t.lower(), "spaced") for t, _ in tt.stammers(l["dub_text"])} for i, l in todo.items()}
    untried = {i: [f for f in tt.FORMS if f not in cur[i].values()] for i in todo}
    with Timer("stammer_check"):
        for rnd in range(len(tt.FORMS) + 1):
            if not todo:
                break
            heard = asr([{"id": str(i), "path": str(res / "lines" / f"{i}.wav")} for i in todo], res, job, sep_cli,
                        f"stammer{rnd}")
            if not heard:
                break
            for i, l in list(todo.items()):
                h = heard.get(str(i), "")
                out[i]["tried"].append({"tts": tts_text(l), "heard": h})
                if tt.stammer_heard_ok(l["dub_text"], h, names):
                    out[i]["ok"] = True
                    good.update(cur[i])
                    metas[i]["stammer_ok"] = True
                    p = res / "lines" / f"{i}.json"
                    p.write_text(json.dumps({**json.loads(p.read_text()), "stammer_ok": True}, indent=2))
                    del todo[i]
                elif not untried[i]:
                    del todo[i]  # nothing left to try
                else:
                    f = untried[i].pop(0)
                    cur[i] = {t: f for t in cur[i]}
                    l["tts_text"] = spoken(l, meta, cur[i])
                    log("stammer", f"#{i}: Whisper heard '{h}' -> trying \"{l['tts_text']}\"")
                    metas[i] = process_line(tts_factory, l, vocals, res, sep_key)
    for o in out.values():
        log("stammer", f"#{o['id']} \"{o['dub_text']}\": {'ok' if o['ok'] else 'STILL MISHEARD'} {o['tried']}")
    return list(out.values()), good


def spoken(ln: dict, meta: dict, forms: dict | None = None) -> str:
    """TTS text for a line: current name respellings + stammer forms."""
    import tts_text as tt  # noqa: PLC0415

    spell = {n: e.get("tts") or n for n, e in (meta.get("glossary") or {}).items()} | ln.get("spell", {})
    return tt.build(ln["dub_text"], spell, {**(meta.get("stammers") or {}), **(ln.get("stammer_forms") or {}),
                                            **(forms or {})})


# ---------------------------------------------------------------- automatic rewrite
def rewrite_loop(lines: list[dict], meta: dict, key: str | None, res: Path, vocals: np.ndarray, sep_key: str,
                 tts_factory, metas: dict[int, dict]) -> list[dict]:
    """Lines that still don't fit: ask Gemini once for a text inside the word range
    (preferring the subtitle wording), regenerate once, keep it only if it fits better.
    Manual override texts are never touched."""
    import gemini_rest as gr  # noqa: PLC0415
    import tts_text as tt  # noqa: PLC0415

    order = sorted(lines, key=lambda l: l["place"])
    todo = [l for l in lines if not l["skip"] and metas[l["id"]].get("needs_rewrite")]
    for l in todo:
        if l.get("text_override"):
            metas[l["id"]]["needs_rewrite"]["note"] = "manual override: not rewritten automatically"
    todo = [l for l in todo if not l.get("text_override")]
    state_p = res / "rewrites_state.json"  # a resumed run must not ask again for the same line
    state = json.loads(state_p.read_text()) if state_p.exists() else []
    mine = {l["id"] for l in lines}
    tried = {(r["id"], r["sub_text"], r["from"], r["target_s"]) for r in state}
    again = [r for r in state if r["kept"] and r["id"] in mine and any(l["id"] == r["id"] and l["dub_text"] == r["to"] for l in lines)]
    todo = [l for l in todo if (l["id"], l["sub_text"], l["dub_text"], metas[l["id"]]["needs_rewrite"]["target_s"])
            not in tried and not any(r["id"] == l["id"] for r in again)]
    if not todo:
        return again
    items, rng = [], {}
    for l in todo:
        nr, k = metas[l["id"]]["needs_rewrite"], order.index(l)
        lo, hi = max(1, int(l["target_w"] * MIN_WPS)), max(1, round(l["target_w"] * MAX_WPS))
        n = gr.word_count(l["dub_text"])
        # the range alone may already contain the failing length: also require the right direction
        lo, hi = (min(n + 1, hi), hi) if nr["problem"] == "too short" else (lo, max(n - 1, lo))
        rng[l["id"]] = (min(lo, hi), hi)
        items.append({"id": l["id"], "subtitle": l["sub_text"], "current": l["dub_text"], "problem": nr["problem"],
                      "target_s": nr["target_s"], "spoken_now_s": nr["got_s"], "min_words": min(lo, hi), "max_words": hi,
                      "ideal_words": int(np.clip(round(n * nr["target_s"] / nr["got_s"]), min(lo, hi), hi)),
                      "previous": order[k - 1]["dub_text"] if k else "",
                      "next": order[k + 1]["dub_text"] if k + 1 < len(order) else ""})
    # second pass of a keyless GPU (Kaggle): the Mac answered last run's requests (job/rewrite_candidates.json)
    cands = {i: c for i, c in REWRITE_CANDIDATES.items() if any(l["id"] == i and l["dub_text"] == c["from"] for l in todo)}
    if not cands and not key and not gr.GROQ_KEY:
        for l in todo:
            metas[l["id"]]["needs_rewrite"]["note"] = "not rewritten here: no LLM key on this GPU (the Mac can answer it)"
        REWRITE_REQUESTS.extend(items)
        log("rewrite", f"{len(todo)} line(s) need a rewrite; no LLM key on this GPU: listed for the Mac (rewrite_requests)")
        return again
    if not cands and not gr.available():
        for l in todo:
            metas[l["id"]]["needs_rewrite"]["note"] = "not rewritten: no LLM available"
        log("rewrite", f"no LLM is available; {len(todo)} line(s) stay as they are")
        return again
    if cands:
        todo = [l for l in todo if l["id"] in cands]
        items = [it for it in items if it["id"] in cands]
    out = []
    with Timer("rewrite"):
        if cands:
            new, model = {i: c["to"] for i, c in cands.items()}, next(iter(cands.values())).get("model", "mac")
            log("rewrite", f"{len(cands)} rewrite(s) answered on the Mac ({model})")
        else:
            new, model = gr.rewrite(items, key, lambda m: log("rewrite", m))
        if model is None:
            for l in todo:
                metas[l["id"]]["needs_rewrite"]["note"] = "not rewritten: no LLM available"
            log("rewrite", f"no LLM available; {len(todo)} line(s) stay as they are (listed under needs_rewrite)")
            return again
        log("rewrite", f"{len(items)} line(s) answered by {model}")
        for l in todo:
            i, text = l["id"], new.get(l["id"], "")
            nr = metas[i]["needs_rewrite"]
            row = {"id": i, "sub_text": l["sub_text"], "from": l["dub_text"], "to": text, "model": model,
                   "target_s": nr["target_s"], "got_before": nr["got_s"], "kept": False}
            out.append(row)
            lo, hi = rng[i]
            if not text or text == l["dub_text"] or not lo <= gr.word_count(text) <= hi:
                row["why"] = "no usable rewrite" + (f" ({gr.word_count(text)} words, range {lo}-{hi})" if text else "")
                log("rewrite", f"#{i}: {row['why']}")
                continue
            files = [res / "lines" / f"{i}.wav", res / "lines" / f"{i}.json"]
            saved, before = [f.read_bytes() for f in files], (l["dub_text"], l.get("tts_text"), l.get("names"), metas[i])
            l["dub_text"], l["names"] = text, tt.names_in(text, meta.get("glossary") or {})
            l["tts_text"] = spoken(l, meta)
            try:
                m = process_line(tts_factory, l, vocals, res, sep_key)
            except Exception as e:  # noqa: BLE001 - put the working version back and go on
                l["dub_text"], l["tts_text"], l["names"], metas[i] = before
                for f, d in zip(files, saved):
                    f.write_bytes(d)
                row["why"] = f"generation failed ({type(e).__name__})"
                log("rewrite", f"#{i}: {row['why']}; keeping the first version")
                continue
            row["got_after"] = m["final_len"]
            row["kept"] = abs(m["final_len"] - nr["target_s"]) < abs(nr["got_s"] - nr["target_s"])
            if row["kept"]:
                metas[i] = m
                l["rewritten_from"] = row["from"]
            else:
                row["why"] = "did not fit better"
                l["dub_text"], l["tts_text"], l["names"], metas[i] = before
                for f, d in zip(files, saved):
                    f.write_bytes(d)
            log("rewrite", f"#{i}: \"{row['from']}\" -> \"{text}\"  {row['got_before']}s -> {row['got_after']}s "
                           f"(target {row['target_s']}s) {'kept' if row['kept'] else 'reverted'}")
    if model:
        write_json(state_p, state + out)
    return again + out


# ---------------------------------------------------------------- TTS speed options
TTS_OPTIONS = {"3 beams, 25 steps (high)": {"num_beams": 3, "steps": 25}, "1 beam, 25 steps": {"num_beams": 1, "steps": 25},
               "3 beams, 15 steps": {"num_beams": 3, "steps": 15}, "1 beam, 15 steps (fast)": {"num_beams": 1, "steps": 15}}


def benchmark_tts(lines: list[dict], meta: dict, res: Path, job: Path, sep_cli: str, tts: TTS) -> list[dict]:
    """Same 3 lines with each option that runs on a T4: time, words heard by Whisper, voice
    similarity to the speaker reference. Reported only; clips in tts_bench/ for listening."""
    import tts_text as tt  # noqa: PLC0415

    cand = sorted((l for l in lines if not l["skip"] and l.get("spk_ref") and not tt.stammers(l["dub_text"])),
                  key=lambda l: l["target_w"])
    if len(cand) < 3:
        return []
    pick = [cand[len(cand) // 4], cand[len(cand) // 2], cand[-1]]
    d = res / "tts_bench"
    d.mkdir(exist_ok=True)
    rows = {o: {"option": o, "seconds": 0.0, "audio_s": 0.0} for o in TTS_OPTIONS}
    items, pairs = [], []
    with Timer("tts_benchmark"):
        for l in pick:
            spk, emo = Path(l["spk_ref"]), res / "refs" / f"{l['id']}.wav"
            # fill the reference caches first, so every option is timed the same way
            tts.generate(spk, emo, "Okay.", TMP / "warm.wav", 1.0, num_beams=1, steps=5)
            for k, (o, kw) in enumerate(TTS_OPTIONS.items()):
                wav = d / f"line{l['id']}_{k}_{o.split(' (')[0].replace(' ', '_')}.wav"
                t = time.time()
                tts.generate(spk, emo, tts_text(l), wav, l["target_w"], **kw)
                rows[o]["seconds"] += time.time() - t
                rows[o]["audio_s"] += dur_of(wav)
                items.append({"id": f"{l['id']}|{o}", "path": str(wav)})
                pairs.append({"id": f"{l['id']}|{o}", "a": str(spk), "b": str(wav)})
        heard = asr(items, res, job, sep_cli, "ttsbench")
        (TMP / "tb.json").write_text(json.dumps(pairs))
        r = subprocess.run([sep_python(sep_cli), str(job / "speaker_embed.py"), "--pairs", str(TMP / "tb.json"),
                            "--out", str(TMP / "tb_out.json"), "--device", EMB_DEVICE], capture_output=True, text=True)
        sims = json.loads((TMP / "tb_out.json").read_text())["sims"] if not r.returncode else {}
    for o, row in rows.items():
        hit = total = 0
        for l in pick:
            ref, hyp = tt._words(l["dub_text"]), tt._words(heard.get(f"{l['id']}|{o}", ""))
            hit += sum(w in hyp for w in ref)
            total += len(ref)
        sv = [sims[f"{l['id']}|{o}"] for l in pick if sims.get(f"{l['id']}|{o}") is not None]
        row.update(rtf=round(row["seconds"] / row["audio_s"], 2), word_accuracy=round(hit / total, 3) if heard else None,
                   voice_sim=round(float(np.mean(sv)), 3) if sv else None, lines=[l["id"] for l in pick],
                   seconds=round(row["seconds"], 1), audio_s=round(row["audio_s"], 1))
        log("bench", f"{o}: {row['seconds']}s, {row['rtf']} s/s, words {row['word_accuracy']}, voice {row['voice_sim']}")
    return list(rows.values())


# ---------------------------------------------------------------- mix
def smooth_mask(intervals: list[tuple[int, int]], n: int) -> np.ndarray:
    """1.0 inside intervals, 0.0 outside, with XFADE_S linear ramps fully outside them."""
    x = int(XFADE_S * SR)
    m = np.zeros(n + 2 * x, dtype=np.float32)
    for a, b in intervals:  # dilate by x so the ramp finishes before the dub starts
        m[max(0, a) : max(0, min(n + 2 * x, b + 2 * x))] = 1.0
    c = np.concatenate([[0.0], np.cumsum(m, dtype=np.float64)])
    w = 2 * x
    avg = (c[w:] - c[:-w]) / w
    return np.clip(avg[:n], 0, 1).astype(np.float32)


BOUNDS: dict[tuple, tuple] = {}  # (line id, line key) -> trimmed audio, trim info


def audible(ln: dict, res: Path, metas: dict[int, dict]) -> tuple[np.ndarray, dict]:
    """The finished line without leading/trailing silence and breaths (cached per line)."""
    import placement as pl  # noqa: PLC0415

    k = (ln["id"], metas[ln["id"]].get("key"))
    if k not in BOUNDS:
        seg = load(res / "lines" / f"{ln['id']}.wav")
        a, b, info = pl.speech_bounds(seg, SR)
        BOUNDS[k] = (seg[a:b], info)
    return BOUNDS[k]


def plan_lines(lines: list[dict], res: Path, metas: dict[int, dict], chunks: list[tuple[float, float]]) -> dict[int, dict]:
    """Final start, speed and length of every dubbed line (placement.py): no speech is cut."""
    import placement as pl  # noqa: PLC0415

    items, floor = [], {}
    for ln in lines:
        if ln["skip"] or metas.get(ln["id"], {}).get("failed"):
            continue  # a line that couldn't be dubbed keeps its original audio
        done = ln["id"] in metas and not metas[ln["id"]].get("skipped") and (res / "lines" / f"{ln['id']}.wav").exists()
        n = len(audible(ln, res, metas)[0]) / SR if done else None
        items.append({"id": ln["id"], "place": pl.anchor(ln), "len": n, "stretch": metas.get(ln["id"], {}).get("stretch")})
        # never start before the chunk the line belongs to: that chunk may already be written
        floor[ln["id"]] = next((a for a, b in chunks if a <= ln["place"] < b), 0.0)
    return pl.plan(items, floor)


def build_mix(lines: list[dict], window: tuple[float, float], vocals: np.ndarray, bg: np.ndarray, orig: np.ndarray,
              keep: list[dict], res: Path, metas: dict[int, dict], chunks: list[tuple[float, float]]) -> tuple[np.ndarray, list[dict]]:
    """English mix of [t0, t1). Lines of the neighbouring chunks are rendered too where they
    reach into the window, so chunk borders are seamless. No speech is ever cut: lines run
    into silence, the next line moves up to 150 ms, or the line is sped up (max 1.10x in
    total); what remains overlaps. Returns (mix, events: overlaps and lines Whisper confirms were stopped mid-word)."""
    n_all = len(bg)
    w0, w1 = int(round(window[0] * SR)), min(n_all, int(round(window[1] * SR)))
    i0, i1 = max(0, w0 - 30 * SR), min(n_all, w1 + 8 * SR)
    v, dub = vocals[i0:i1], np.zeros((i1 - i0, bg.shape[1]), dtype=np.float32)
    plan = plan_lines(lines, res, metas, chunks)
    duck: list[tuple[int, int]] = []
    extra: list[tuple[int, int]] = []  # Japanese heard under the dub: lower the original more there
    spans: list[tuple[int, int]] = []
    events = []
    for ln in lines:
        if ln["skip"] or ln["id"] not in plan or metas.get(ln["id"], {}).get("failed"):
            continue  # original vocals stay (handled by the mask below)
        p = plan[ln["id"]]
        s0 = int(round(p["start"] * SR))
        if s0 >= i1 or max(s0, int(ln["end"] * SR)) + int(p["len"] * SR) < i0:
            continue
        pad, end = int(DUCK_PAD_S * SR), s0
        mine = window[0] <= ln["place"] < window[1]
        m = metas.get(ln["id"], {})
        if ln["id"] in metas and not m.get("skipped") and (res / "lines" / f"{ln['id']}.wav").exists():
            seg, info = audible(ln, res, metas)
            if p["speed"] > 1.001:
                src, dst = TMP / f"sp_{ln['id']}.wav", TMP / f"sp_{ln['id']}_x.wav"
                save(src, seg)
                ffmpeg("-i", str(src), "-af", f"atempo={p['speed']:.4f}", "-ar", str(SR), "-ac", "2", str(dst))
                seg = load(dst)
            ref = vocals[int(ln["place"] * SR) : int(ln["place_end"] * SR)]
            g_ref, g_gen = rms(ref), rms(seg)
            gain = float(np.clip(g_ref / g_gen, 0.25, 4.0)) if g_ref > 1e-4 and g_gen > 1e-4 else 1.0
            # fades only cover the silence kept around the speech (or 5 ms if there is none)
            seg = fade(seg * gain, 0.005, 0.005 if m.get("ending", {}).get("cut") else 0.04)
            a, b = max(s0, i0), min(i1, s0 + len(seg))
            if b > a:
                dub[a - i0 : b - i0] += seg[a - s0 : b - s0]
            end = s0 + len(seg)
            spans.append((s0 - i0, end - i0))
            if mine:
                m.update(gain=round(gain, 2), placed={**p, "trim_lead_ms": info["lead_ms"], "trim_tail_ms": info["tail_ms"]})
                if p["overlap_ms"] > 0:
                    events.append({"id": ln["id"], "dub_text": ln["dub_text"], "what": f"overlaps the next line by {p['overlap_ms']} ms (nothing cut)"})
                if (ending := m.get("ending", {})).get("cut"):
                    events.append({"id": ln["id"], "dub_text": ln["dub_text"],
                                   "what": f"TTS stopped mid-word: ends loud and Whisper heard '{ending.get('heard', '')[-40:]}'"})
        if ln.get("duck_extra"):
            pad = int(BLEED_PAD_S * SR)
        span = (min(s0, int(ln["start"] * SR)) - pad - i0, max(end, int(ln["end"] * SR), int(ln["place_end"] * SR)) + pad - i0)
        duck.append(span)
        if ln.get("duck_extra"):
            extra.append(span)
    mask = smooth_mask(duck, len(v))[:, None]
    bg_gain = 1.0 - (1.0 - BLEED_GAIN) * smooth_mask(extra, len(v))[:, None] if extra else 1.0
    mix = soft_limit(dub + v * (1.0 - mask) + bg[i0:i1] * bg_gain)
    speaking = np.zeros(len(mix), dtype=bool)
    for a, b in spans:
        speaking[max(0, a) : max(0, b)] = True
    for r in keep:  # opening / ending: the untouched original, faded at the edges
        a, b = int(r["start"] * SR) - i0, int(r["end"] * SR) - i0
        x = int(0.02 * SR)
        idx = np.arange(len(mix))
        g = np.clip(np.minimum((idx - a) / x + 1, (b - idx) / x + 1), 0, 1).astype(np.float32)[:, None]
        # never fade the original in over a dubbed line that runs past the border
        mix = np.where(speaking[:, None], mix, mix * (1 - g) + orig[i0:i1] * g)
    return mix[w0 - i0 : w1 - i0], events


def soft_limit(x: np.ndarray, knee: float = 0.85, ceiling: float = 0.98) -> np.ndarray:
    """Zero-latency soft limiter: untouched below `knee`, tanh-compressed above it.
    (ffmpeg's alimiter adds lookahead delay, which would shift the track vs. video.)"""
    a = np.abs(x)
    over = a > knee
    if not over.any():
        return x
    y = x.copy()
    room = ceiling - knee
    y[over] = np.sign(x[over]) * (knee + room * np.tanh((a[over] - knee) / room))
    return y


# ---------------------------------------------------------------- voice match
def voice_similarity(lines: list[dict], vocals: np.ndarray, res: Path, job: Path, sep_cli: str,
                     metas: dict[int, dict], speakers: list[dict]) -> None:
    """Speaker embeddings (WeSpeaker ResNet34) of every English line and its Japanese
    original: similarity per line, and per character how alike its English lines sound."""
    tmp = TMP / "spk"
    tmp.mkdir(parents=True, exist_ok=True)
    items = []
    for ln in lines:
        w = res / "lines" / f"{ln['id']}.wav"
        if ln["skip"] or not w.exists():
            continue
        a = tmp / f"orig_{ln['id']}.wav"
        save(a, vocals[int(ln["place"] * SR) : int(ln["place_end"] * SR)])
        items += [{"id": f"j{ln['id']}", "path": str(a)}, {"id": f"e{ln['id']}", "path": str(w)}]
    (tmp / "items.json").write_text(json.dumps(items))
    with Timer("voice_similarity"):
        r = subprocess.run([sep_python(sep_cli), str(job / "speaker_embed.py"), "--embed", str(tmp / "items.json"),
                            "--out", str(tmp / "embs.json"), "--device", EMB_DEVICE], text=True, capture_output=True)
    if r.returncode:
        log("spk", f"voice similarity failed: {r.stderr.strip()[-300:]}")
        return
    data = json.loads((tmp / "embs.json").read_text())
    DEVICES["voice_similarity"] = data["device"]
    E = {k: np.array(v) for k, v in data["embs"].items() if v is not None}
    for ln in lines:
        j, e = E.get(f"j{ln['id']}"), E.get(f"e{ln['id']}")
        if ln["id"] in metas and not ln["skip"]:
            metas[ln["id"]]["voice_sim"] = None if j is None or e is None else round(float(j @ e), 3)
            metas[ln["id"]]["voice_sim_method"] = f"{data['model']} (worker, clean vocals vs clean line)"
    for spk in speakers:
        for key, pre in (("consistency", "e"), ("jp_consistency", "j")):
            X = [E[f"{pre}{i}"] for i in spk["lines"] if f"{pre}{i}" in E]
            if len(X) > 1:
                S = np.array(X) @ np.array(X).T
                spk[key] = round(float((S.sum() - np.trace(S)) / (len(X) * (len(X) - 1))), 3)


# ---------------------------------------------------------------- chunks
def plan_chunks(lines: list[dict], total: float) -> list[tuple[float, float]]:
    """~3-minute chunks, each border in the widest pause near its ideal position."""
    n = max(1, round(total / CHUNK_S))
    spans = sorted((min(l["start"], l["place"]), max(l["end"], l["place_end"])) for l in lines)
    pauses, t = [], 0.0
    for a, b in spans + [(total, total)]:
        if a > t:
            pauses.append((t, a))
        t = max(t, b)
    edges = [0.0]
    for k in range(1, n):
        ideal = total * k / n
        near = [p for p in pauses if abs((p[0] + p[1]) / 2 - ideal) < CHUNK_S / 3 and p[0] > edges[-1]]
        if near:
            a, b = max(near, key=lambda p: min(p[1] - p[0], 3.0) - abs((p[0] + p[1]) / 2 - ideal) / 60)
            edges.append(round(float(np.clip(ideal, a + min(0.3, (b - a) / 2), b - min(0.3, (b - a) / 2))), 3))
    edges.append(total)
    return list(zip(edges, edges[1:]))


def chunk_key(chunk: tuple[float, float], lines: list[dict], sep_key: str) -> str:
    """Everything a finished chunk depends on (not the GPU: a resume may get another one)."""
    import placement as pl  # noqa: PLC0415

    ident = [CACHE_VERSION, VOICE_SETTINGS, sep_key, chunk, "mix", MIX_VERSION, pl.VERSION,
             [[l["id"], l["sub_text"], l["job_text"], l["skip"], l["place"], l["place_end"], l.get("runon"),
               l.get("spk_ref_hash", "own")] for l in lines]]
    if cands := [REWRITE_CANDIDATES[l["id"]] for l in lines if l["id"] in REWRITE_CANDIDATES]:
        ident.append(cands)  # only then: a chunk without the Mac's rewrites keeps its key
    if fixes := [[l["id"], take_fix(l)] for l in lines if take_fix(l)]:
        ident.append(fixes)  # the same: only chunks with a fixed line get a new key
    if ducked := [l["id"] for l in lines if l.get("duck_extra")]:
        ident.append(["duck", ducked])  # the same for lines whose original is lowered more
    return hashlib.sha1(json.dumps(ident, ensure_ascii=False).encode()).hexdigest()[:16]


LINE_KEYS = ("id", "start", "end", "duration", "sub_text", "dub_text", "tts_text", "skip", "emotion_hint", "split_method",
             "place", "place_end", "voice_source", "jp_start", "jp_end", "speaker", "names", "character",
             "character_confidence", "speaker_like", "character_override", "chant", "rewritten_from", "text_override",
             "borrow_s", "duck_extra", *TAKE_KEYS)


def fmt_min(sec: float) -> str:
    return f"{sec / 60:.0f} min" if sec >= 90 else f"{sec:.0f} s"


# ---------------------------------------------------------------- main
def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--job", type=Path, default=Path("/content/job"))
    ap.add_argument("--results", type=Path, default=None, help="results/cache dir (default: <job>/results); can be on Drive")
    ap.add_argument("--zip-out", type=Path, default=None, help="write the results zip here when done")
    ap.add_argument("--indextts-dir", type=Path, default=Path("/content/index-tts"))
    ap.add_argument("--model-dir", type=Path, default=None, help="default: <indextts-dir>/checkpoints_2")
    ap.add_argument("--speaker-threshold", type=float, default=None,
                    help="cosine threshold to group lines into one speaker (default in speaker_embed.py)")
    ap.add_argument("--sep-model-dir", default=SEP_MODEL_DIR)
    ap.add_argument("--fresh", action="store_true", help="delete this clip's cache first (do not use to resume)")
    ap.add_argument("--sep-cli", default=shutil.which("audio-separator") or "/usr/local/bin/audio-separator")
    ap.add_argument("--remix-only", action="store_true",
                    help="no GPU: re-mix the chunks from the lines already in --results; fails if a line is missing")
    ap.add_argument("--py", default=None, help="Python with onnxruntime for VAD/embeddings (default: audio-separator's)")
    ap.add_argument("--tts-quality", choices=list(TTS_QUALITY), default="fast",
                    help="fast: 1 beam + 15 steps; high: 3 beams + 25 steps (slower). Changing it regenerates lines")
    ap.add_argument("--benchmark", action="store_true",
                    help="compare separation and TTS speed options (uses the faster separation if bleed is similar)")
    args = ap.parse_args()
    gemini_key = os.environ.pop("GEMINI_API_KEY", None)  # not inherited by the subprocesses
    groq_key = os.environ.pop("GROQ_API_KEY", None)
    import gemini_rest  # noqa: PLC0415
    gemini_rest.GROQ_KEY = groq_key
    try:  # Gemini models the Mac already found out of quota today: no failed requests for them here
        gemini_rest._out.update(json.loads((args.job / "lines.json").read_text()).get("llm_out") or [])
    except (OSError, ValueError):
        pass
    VOICE_SETTINGS.update(TTS_QUALITY[args.tts_quality])
    if args.py:
        PY_OVERRIDE.append(args.py)
    global REMIX_ONLY
    REMIX_ONLY = args.remix_only
    sys.path.insert(0, str(args.job))
    import tts_text as tt  # noqa: PLC0415
    from pack_results import pack  # noqa: PLC0415

    model_dir = args.model_dir or args.indextts_dir / "checkpoints_2"
    t_start, job, sep_cli = time.time(), args.job, args.sep_cli
    res = args.results or job / "results"
    if args.fresh and res.exists():
        log("job", "FRESH: deleting the cache of this clip")
        shutil.rmtree(res)
    for d in (res, res / "lines", res / "refs", res / "chunks"):
        d.mkdir(parents=True, exist_ok=True)
    meta = json.loads((job / "lines.json").read_text())
    cand_p = job / "rewrite_candidates.json"
    REWRITE_CANDIDATES.update({c["id"]: c for c in (json.loads(cand_p.read_text()) if cand_p.exists() else [])})
    lines, keep = meta["lines"], meta.get("keep_original") or []
    for ln in lines:
        ln["job_text"] = ln["dub_text"]
        ln["skip"] = bool(ln["skip"] or not ln["dub_text"].strip())
    by_id = {ln["id"]: ln for ln in lines}
    log("job", f"{meta['clip_id']}: {meta['duration']:.0f}s, {len(lines)} lines ({sum(not l['skip'] for l in lines)} to dub), "
               f"cache {res}")
    r = subprocess.run(["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader"],
                       capture_output=True, text=True) if shutil.which("nvidia-smi") else None
    GPU["name"] = r.stdout.strip().split(",")[0] if r and r.stdout.strip() else "none"
    log("gpu", r.stdout.strip() if r and r.stdout.strip() else "no NVIDIA GPU found")

    dl = Path("/content/downloads.json")  # written by the notebook's install cell
    if dl.exists():
        DOWNLOADS.update(json.loads(dl.read_text()))
    st = Path("/content/setup.json")  # setup time and where each part came from (runtime cache or install)
    setup_info = json.loads(st.read_text()) if st.exists() else None
    if setup_info:
        log("setup", f"{setup_info['seconds']}s: " + ", ".join(f"{q['part']} {q['seconds']}s ({q['source']})"
                                                              for q in setup_info.get("parts", [])))
    tim_p = res / "timings.json"  # accumulated over all sessions of this job
    prior = json.loads(tim_p.read_text()) if tim_p.exists() else {"timings": {}, "stages": {}, "sessions": []}

    def total_times(live: dict, old: dict) -> dict:
        return {k: live.get(k, 0.0) + old.get(k, 0.0) for k in [*old, *[k for k in live if k not in old]]}

    def rewrite_requests() -> list[dict]:  # kept over sessions (a resumed run does not redo finished chunks)
        rp = res / "rewrite_requests.json"
        old = {r["id"]: r for r in (json.loads(rp.read_text()) if rp.exists() else [])}
        old.update({r["id"]: r for r in REWRITE_REQUESTS})
        reqs = [r for i, r in sorted(old.items()) if i not in REWRITE_CANDIDATES]  # answered: tried in this run
        write_json(rp, reqs)
        return reqs

    def save_times(finished: bool = False) -> dict:
        # per-session timings: a first session that finishes the job is a single complete run,
        # which is what the Mac's pre-flight estimate learns speed from (sums over re-runs are not)
        sess = {"gpu": GPU.get("name"), "precision": GPU.get("precision"), "minutes": round((time.time() - t_start) / 60, 1),
                "timings": {k: round(v, 1) for k, v in TIMINGS.items()}, "first_session": not prior["sessions"],
                "finished": finished}
        d = {"timings": total_times(TIMINGS, prior["timings"]), "stages": total_times(TTS_STAGES, prior["stages"]),
             "sessions": [*prior["sessions"], sess]}
        write_json(tim_p, d)
        return d

    vocals, bg, orig, sep_key, sep_bench = separate(job, res, sep_cli, args.sep_model_dir, meta.get("sep_choice"),
                                                    args.benchmark, keep, lines)
    total = len(orig) / SR
    refine_split_groups(lines, vocals)
    measure_voice(lines, res, job, sep_cli, total)
    global BUILTIN_DIR
    BUILTIN_DIR = args.indextts_dir / "examples" if args.indextts_dir else None
    speakers = speaker_bank(lines, vocals, bg, res, job, sep_cli, sep_key, args.speaker_threshold,
                            meta.get("character_trust", True))
    if n := force_banks(lines, speakers, res, vocals, bg):
        log("spk", f"{n} line(s) re-dubbed in their character's voice")
    voice_refs(lines, vocals, bg, res, job, sep_cli)
    bleed = set(optional("bleed check", find_bleed, [], lines, bg, res, job, sep_cli))
    for l in lines:
        if l["id"] in bleed:
            l["duck_extra"] = True
    if n := sum(bool(l.get("duck_extra")) for l in lines):
        log("mix", f"{n} line(s) with Japanese under the dub: the original is lowered more there")
    save_times()

    # what earlier sessions (or chunks) found out about names, stammers and rewrites
    names_p, forms_p, rew_p = res / "names_state.json", res / "stammer_state.json", res / "rewrites_state.json"
    read = lambda p, d: json.loads(p.read_text()) if p.exists() else d  # noqa: E731
    # Only state from earlier sessions of THIS job: a new job already carries everything the
    # Mac merged (assemble -> glossary), and older findings must not undo the Mac's choices.
    job_tag = hashlib.sha1(json.dumps([meta.get("glossary"), meta.get("stammers")], sort_keys=True,
                                      ensure_ascii=False).encode()).hexdigest()[:16]
    mine = lambda d: d.get("updates", {}) if isinstance(d, dict) and d.get("job") == job_tag else {}  # noqa: E731
    name_updates, forms = mine(read(names_p, {})), mine(read(forms_p, {}))
    meta["glossary"] = {**(meta.get("glossary") or {}), **name_updates}
    meta["stammers"] = {**(meta.get("stammers") or {}), **forms}

    tts_holder: dict[str, TTS] = {}

    def tts_factory() -> TTS:  # lazy: a fully cached re-run never loads the model
        if args.remix_only:
            raise RuntimeError("--remix-only, but this line is not in the results cache (or its text/voice changed)")
        if "t" not in tts_holder:
            tts_holder["t"] = TTS(args.indextts_dir, model_dir)
        return tts_holder["t"]

    chunks = plan_chunks(lines, total)
    members = [[l for l in lines if a <= l["place"] < b or (k == len(chunks) - 1 and l["place"] >= b)]
               for k, (a, b) in enumerate(chunks)]
    keys = [chunk_key(c, m, sep_key) for c, m in zip(chunks, members)]
    metas: dict[int, dict] = {}
    done: list[dict] = []
    for k in range(len(chunks)):  # finished chunks, in time order, up to the first gap
        p = res / "chunks" / f"chunk_{k:03d}.json"
        d = read(p, None)
        if not d or d["key"] != keys[k] or not (res / "chunks" / d["mix"]).exists():
            break
        for l in d["lines"]:
            by_id[l["id"]].update(l)
        metas.update({int(i): m for i, m in d["metas"].items()})
        done.append(d)
    log("job", f"{len(chunks)} chunk(s); {len(done)} already finished"
               + (f", continuing at {mmss(chunks[len(done)][0])}" if 0 < len(done) < len(chunks) else ""))
    tts_bench = read(res / "tts_bench.json", [])

    def report(partial: bool) -> dict:
        t = save_times(finished=not partial)
        dur = total
        tm = t["timings"]
        dub_end = done[-1]["end"] if done else 0.0
        speed = {}
        for n in ("separation", "vad", "speakers", "tts_generate", "rewrite", "name_check", "stammer_check", "retake",
                  "mix", "voice_similarity"):
            if n in tm:
                span = dur if n in ("separation", "vad", "speakers") else max(1.0, dub_end)
                speed[n] = {"seconds": round(tm[n], 1), "per_audio_second": round(tm[n] / span, 3)}
        for n, v in t["stages"].items():
            speed[f"  tts: {n}"] = {"seconds": round(v, 1), "per_audio_second": round(v / max(1.0, dub_end), 3)}
        est = {"clip_seconds": round(dur, 1), "episode_seconds": round(meta.get("episode_duration") or dur, 1)}
        est["total_minutes"] = round(sum(v["per_audio_second"] for n, v in speed.items() if not n.startswith(" "))
                                     * est["episode_seconds"] / 60, 1)
        fin = {l["id"] for d in done for l in d["lines"]}
        gather = lambda f: [x for d in done for x in d[f]]  # noqa: E731
        rep = {"clip_id": meta["clip_id"], "series": meta.get("series"), "video": meta["video"], "start": meta["start"],
               "duration": meta["duration"], "full": bool(meta.get("full")), "fresh": args.fresh,
               "partial": partial, "dub_end": round(dub_end, 3), "keep_original": keep,
               "chunks": [{k: d[k] for k in ("index", "start", "end", "mix", "seconds", "gpu", "precision")} for d in done],
               "chunks_total": len(chunks), "gpu": GPU.get("name"), "precision": GPU.get("precision"),
               "tts_quality": f"{args.tts_quality} ({VOICE_SETTINGS['num_beams']} beam(s), {VOICE_SETTINGS['steps']} steps)",
               "gemini_key": bool(gemini_key), "groq_key": bool(groq_key), "sessions": t["sessions"], "devices": DEVICES, "timings_s": {k: round(v, 1) for k, v in tm.items()},
               "full_episode_estimate_s": est, "speed": speed, "downloads_s": DOWNLOADS, "setup": setup_info,
               "needs_rewrite": [{"id": i, "dub_text": by_id[i]["dub_text"], **m["needs_rewrite"]}
                                 for i, m in sorted(metas.items()) if i in fin and m.get("needs_rewrite")],
               "speakers": speakers, "speaker_disagreements": DISAGREEMENTS,
               "speaker_decisions": meta.get("speaker_decisions", []), "rewrites": gather("rewrites"), "rewrite_requests": rewrite_requests(),
               "stammers": gather("stammers"), "stammer_forms": forms, "glossary_updates": name_updates,
               "cut_lines": gather("cut_lines"), "separation_variant": sep_key.split("|")[1],
               "separation_benchmark": sep_bench, "tts_benchmark": tts_bench,
               "lines": [{**{k: ln[k] for k in LINE_KEYS if k in ln},
                          **(metas[ln["id"]] if ln["id"] in fin else {"pending": True})} for ln in lines]}
        write_json(res / "report.json", rep)
        return rep

    if not args.remix_only and (upd := retry_names(lines, meta["glossary"], res, job, sep_cli, vocals, tts_factory)):
        name_updates.update(upd)
        meta["glossary"].update(upd)
        write_json(names_p, {"job": job_tag, "updates": name_updates})
    work_s = lambda ms: sum(0.5 + l["target_w"] for l in ms if not l["skip"])  # noqa: E731
    retake_budget = int(RETAKE_SHARE * sum(not l["skip"] for l in lines)) \
        - sum(1 for m in metas.values() if m.get("retakes"))  # cap per job, earlier chunks included
    session_work, session_t = 0.0, 0.0
    for k in range(len(done), len(chunks)):
        c0, ms = time.time(), members[k]
        log("chunk", f"{k + 1}/{len(chunks)}: {mmss(chunks[k][0])}-{mmss(chunks[k][1])}, "
                     f"{sum(not l['skip'] for l in ms)} lines to dub")
        saved = {(r["id"], r["sub_text"], r["from"]): r["to"] for r in read(rew_p, []) if r["kept"]}
        for ln in ms:
            new = saved.get((ln["id"], ln["sub_text"], ln["dub_text"]))
            if new and not ln["skip"] and not ln.get("text_override"):
                ln["rewritten_from"], ln["dub_text"] = ln["dub_text"], new
                ln["names"] = tt.names_in(new, meta["glossary"])
            if not ln["skip"]:
                ln["tts_text"] = spoken(ln, meta)
        cm: dict[int, dict] = {}
        gen0 = TIMINGS.get("tts_generate", 0.0)
        with Timer("tts_total"):
            # speaker by speaker: IndexTTS2 caches the last voice reference, so alternating is slower
            for ln in sorted(ms, key=lambda l: (l.get("speaker") or "~", l["place"])):
                cm[ln["id"]] = ({"id": ln["id"], "skipped": True, "warnings": []} if ln["skip"]
                                else process_line(tts_factory, ln, vocals, res, sep_key))
        first_pass = TIMINGS.get("tts_generate", 0.0)
        if args.remix_only:
            rewrites, upd, st, new_forms = [], {}, [], {}
        try:
            rewrites = [] if args.remix_only else rewrite_loop(ms, meta, gemini_key, res, vocals, sep_key, tts_factory, cm)
        except Exception as e:  # noqa: BLE001 - rewrites are optional; the dub goes on without them
            log("rewrite", f"skipped for this chunk ({type(e).__name__}: {str(e)[:150]})")
            rewrites = []
        upd = {} if args.remix_only else optional("name check", verify_names, {}, ms, meta["glossary"], res, job,
                                                   sep_cli, vocals, sep_key, tts_factory, cm)
        if upd:
            name_updates.update(upd)
            meta["glossary"].update(upd)
            write_json(names_p, {"job": job_tag, "updates": name_updates})
        st, new_forms = ([], {}) if args.remix_only else optional("stammer check", verify_stammers, ([], {}), ms, meta, res,
                                                                  job, sep_cli, vocals, sep_key, tts_factory, cm)
        if new_forms:
            forms.update(new_forms)
            meta["stammers"].update(new_forms)
            write_json(forms_p, {"job": job_tag, "updates": forms})
        if not args.remix_only:
            retaken = optional("retakes", retake_lines, [], ms, cm, res, job, sep_cli, vocals, sep_key, tts_factory,
                               retake_budget)
            retake_budget -= len(retaken)
        if first_pass > gen0:  # regenerations are already inside rewrite/name/stammer times
            TIMINGS["tts_generate"] = first_pass
        if args.benchmark and not tts_bench and k == 0:
            try:
                tts_bench = benchmark_tts(ms, meta, res, job, sep_cli, tts_factory())
                write_json(res / "tts_bench.json", tts_bench)
            except Exception as e:  # noqa: BLE001 - optional measurement
                log("bench", f"TTS benchmark failed: {type(e).__name__}: {str(e)[:200]}")
        metas.update(cm)
        optional("ending check", check_endings, 0, ms, res, job, sep_cli, metas, use_asr=not args.remix_only)
        with Timer("mix"):
            mix, cuts = build_mix(lines, chunks[k], vocals, bg, orig, keep, res, metas, chunks)
        save_flac(res / "chunks" / f"chunk_{k:03d}.flac", mix)
        sec = time.time() - c0
        d = {"index": k, "key": keys[k], "start": chunks[k][0], "end": chunks[k][1], "mix": f"chunk_{k:03d}.flac",
             "seconds": round(sec, 1), "gpu": GPU.get("name"), "precision": GPU.get("precision"), "cut_lines": cuts,
             "rewrites": rewrites, "stammers": st,
             "lines": [{x: l[x] for x in ("id", "dub_text", "tts_text", "names", "rewritten_from") if x in l} for l in ms],
             "metas": cm}
        write_json(res / "chunks" / f"chunk_{k:03d}.json", d)
        done.append(json.loads(json.dumps(d)))
        report(partial=True)
        session_work += work_s(ms)
        session_t += sec - TIMINGS.get("tts_load", 0.0) * (k == len(done) - 1 and session_t == 0)
        left = sum(work_s(m) for m in members[k + 1 :])
        eta = left * session_t / session_work if session_work else 0.0
        pct = 100 * chunks[k][1] / total
        log("progress", f"chunk {k + 1}/{len(chunks)} finished in {fmt_min(sec)}; dubbed up to {mmss(chunks[k][1])} ({pct:.0f}%)"
                        + (f"; about {fmt_min(eta)} left" if left else "; all chunks done"))

    DEVICES.setdefault("tts", "not loaded (everything cached)")
    DEVICES["mix"] = "CPU"
    ASR.close()
    voice_similarity(lines, vocals, res, job, sep_cli, metas, speakers)
    rep = report(partial=False)

    print("\n================ summary ================")
    print(f"  GPU     {rep['gpu']}, precision {rep['precision'] or 'n/a (nothing generated this session)'}")
    for x in rep["sessions"]:
        print(f"  session {x['gpu']} {x['precision'] or ''}: {x['minutes']} min")
    for k, v in DEVICES.items():
        print(f"  device  {k:<11} {v}")
    for k, v in rep["timings_s"].items():
        print(f"  time    {k:<22} {v:7.1f}s")
    for k, v in rep["speed"].items():
        print(f"  speed   {k:<18} {v['per_audio_second']:6.3f} s per second of playback ({rep['gpu']})")
    for k, v in DOWNLOADS.items():
        print(f"  weights {k}: {v}s download (one-time, not counted above)")
    for x in speakers:
        print(f"  VOICE   {x['name']}: {x['line_count']} lines, {x['seconds']:.0f}s, consistency {x.get('consistency')}, "
              f"{'voice bank ' + str(x['bank']['seconds']) + 's' if x.get('bank') else 'own clips'}  e.g. {' | '.join(x['samples'])}")
    ok = [m for m in metas.values() if m.get("end_error_ms") is not None]
    if ok:
        within = sum(abs(m["end_error_ms"]) <= END_TOL_S * 1000 for m in ok)
        print(f"  timing  {within}/{len(ok)} lines end within +-{END_TOL_S * 1000:.0f} ms of the Japanese voice")
    if not gemini_key and not groq_key:
        print("  REWRITES were OFF: no GEMINI_API_KEY or GROQ_API_KEY (Colab: key icon, switch on 'Notebook access' for THIS notebook)")
    print(f"  {len(DISAGREEMENTS)} lines that may have the wrong speaker, {len(rep['needs_rewrite'])} lines still need a rewrite, "
          f"{len(rep['cut_lines'])} lines shortened/overlapping (details in report.json)")
    if args.zip_out:
        z = pack(res, args.zip_out)
        log("zip", f"wrote {z} ({z.stat().st_size / 1e6:.1f} MB)")
    shutil.rmtree(TMP, ignore_errors=True)


if __name__ == "__main__":
    main()

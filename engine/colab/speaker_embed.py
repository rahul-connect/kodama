"""Speaker-embedding similarity with WeSpeaker ResNet34-LM (ONNX, VoxCeleb).

Shared by the Colab worker (GPU via onnxruntime-gpu) and the Mac evaluator (CPU),
so voice-match scores are comparable across runs. Needs only numpy + onnxruntime.

CLI (used by the worker, run with a Python that has onnxruntime):
    python speaker_embed.py --pairs pairs.json --out sims.json [--device cuda]
pairs.json: [{"id": 3, "a": "orig.wav", "b": "dub.wav"}, ...]  (16 kHz mono WAV or any
format ffmpeg can read)
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import time
import urllib.request
from functools import lru_cache
from pathlib import Path

import numpy as np

MODEL_URL = "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/resolve/main/voxceleb_resnet34_LM.onnx"
MODEL_NAME = "wespeaker-voxceleb-resnet34-LM"
SR = 16000
MIN_SECONDS = 0.5  # shorter clips give unreliable embeddings


def model_path() -> Path:
    d = Path(os.environ.get("KODAMA_MODELS", Path.home() / ".cache" / "kodama" / "models"))
    d.mkdir(parents=True, exist_ok=True)
    p = d / "voxceleb_resnet34_LM.onnx"
    if not p.exists():
        print(f"[spk] downloading {MODEL_NAME} (26 MB) ...", flush=True)
        tmp = p.with_suffix(".part")
        urllib.request.urlretrieve(MODEL_URL, tmp)
        tmp.rename(p)
    return p


@lru_cache(maxsize=2)
def session(device: str = "cpu"):
    import onnxruntime as ort  # noqa: PLC0415

    providers = ["CPUExecutionProvider"]
    if device == "cuda" and "CUDAExecutionProvider" in ort.get_available_providers():
        providers = ["CUDAExecutionProvider", "CPUExecutionProvider"]
    s = ort.InferenceSession(str(model_path()), providers=providers)
    return s


def session_device(device: str = "cpu") -> str:
    p = session(device).get_providers()[0]
    return "GPU (onnxruntime CUDA)" if p.startswith("CUDA") else "CPU (onnxruntime)"


# ------------------------------------------------------------ Kaldi-compatible fbank
@lru_cache(maxsize=1)
def _mel_banks(num_bins: int = 80, n_fft: int = 512, low: float = 20.0, high: float = SR / 2) -> np.ndarray:
    mel = lambda f: 1127.0 * np.log(1.0 + f / 700.0)  # noqa: E731
    n_bins_fft = n_fft // 2
    fft_freqs = np.arange(n_bins_fft) * SR / n_fft
    m_fft = mel(fft_freqs)
    m_lo, m_hi = mel(low), mel(high)
    delta = (m_hi - m_lo) / (num_bins + 1)
    banks = np.zeros((num_bins, n_bins_fft + 1), dtype=np.float32)  # last (Nyquist) column stays 0
    for b in range(num_bins):
        left, center, right = m_lo + b * delta, m_lo + (b + 1) * delta, m_lo + (b + 2) * delta
        up = (m_fft - left) / (center - left)
        down = (right - m_fft) / (right - center)
        banks[b, :n_bins_fft] = np.maximum(0.0, np.minimum(up, down))
    return banks


def fbank(wave: np.ndarray, num_bins: int = 80) -> np.ndarray:
    """80-dim log-mel fbank like torchaudio.compliance.kaldi.fbank (dither=0), then CMN."""
    x = wave.astype(np.float64) * 32768.0  # WeSpeaker scales to int16 range
    flen, shift, n_fft = 400, 160, 512
    if len(x) < flen:
        x = np.pad(x, (0, flen - len(x)))
    n = 1 + (len(x) - flen) // shift
    frames = np.lib.stride_tricks.sliding_window_view(x, flen)[::shift][:n].copy()
    frames -= frames.mean(axis=1, keepdims=True)  # remove DC
    frames[:, 1:] -= 0.97 * frames[:, :-1]  # pre-emphasis (kaldi order: back to front)
    frames[:, 0] -= 0.97 * frames[:, 0]
    win = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(flen) / (flen - 1))) ** 0.85  # povey
    spec = np.abs(np.fft.rfft(frames * win, n=n_fft)) ** 2
    feats = np.log(np.maximum(spec @ _mel_banks(num_bins).T, np.finfo(np.float32).eps))
    feats -= feats.mean(axis=0, keepdims=True)
    return feats.astype(np.float32)


def embed(wave16k: np.ndarray, device: str = "cpu") -> np.ndarray | None:
    if len(wave16k) < MIN_SECONDS * SR:
        return None
    s = session(device)
    e = s.run(None, {"feats": fbank(wave16k)[None]})[0][0]
    return e / (np.linalg.norm(e) + 1e-9)


def similarity(a16k: np.ndarray, b16k: np.ndarray, device: str = "cpu") -> float | None:
    ea, eb = embed(a16k, device), embed(b16k, device)
    if ea is None or eb is None:
        return None
    return float(np.dot(ea, eb))


def load16k(path: str | Path) -> np.ndarray:
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"],
                         check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32)


# ------------------------------------------------------------ speaker clustering
SPEAKER_THRESHOLD = 0.40  # average-linkage cosine to join two groups (same speaker, clean vocals)
MIN_SPEAKER_AUDIO = 3.0  # s; smaller groups are merged into the closest speaker
SAME_CHARACTER_JOIN = 0.32  # average-linkage bar between groups Gemini gives the same character
SAME_CHARACTER_MIN_SIM = 0.10  # merge floor when Gemini says both are the same character
MERGE_MIN_SIM = 0.30  # ...unless even the closest is below this: then those lines keep their own clip as voice


def cluster_speakers(embs: dict, durs: dict, order: list, threshold: float = SPEAKER_THRESHOLD,
                     min_audio: float = MIN_SPEAKER_AUDIO, characters: dict | None = None,
                     forced: dict | None = None, forced_character: dict | None = None,
                     hints: dict | None = None) -> tuple[dict, list[dict]]:
    """Average-linkage agglomerative clustering of line embeddings (numpy only).
    Returns ({line_id: "S1"}, [{"speaker", "lines", "seconds", "merged": [...]}]).
    Speakers are numbered by first appearance. Lines without an embedding are left out,
    unless `characters` ({line_id: name}, Gemini's guess) places them with a group.
    Two lines with different known characters never share a group.
    forced: {line_id: like_line_id} (manual speaker_like): joins that line's group.
    forced_character ({line_id: name}, manual): joins that character's biggest group whatever
    the voice sounds like; hints ({line_id: name}) say who a group is."""
    forced, manual = forced or {}, forced_character or {}
    chars = {i: c.strip().lower() for i, c in (characters or {}).items() if c and c.strip().lower() != "unknown"}
    ids = [i for i in order if embs.get(i) is not None and i not in forced and i not in manual]
    if not ids:
        return {}, []
    X = np.array([embs[i] for i in ids], dtype=np.float64)
    X /= np.linalg.norm(X, axis=1, keepdims=True) + 1e-9
    S = X @ X.T
    groups = [[k] for k in range(len(ids))]
    names = lambda g: {chars[ids[k]] for k in g if ids[k] in chars}  # noqa: E731
    compatible = lambda a, b: len(names(a) | names(b)) <= 1  # noqa: E731
    # average linkage with running averages (Lance-Williams): fast enough for a whole episode
    n = len(ids)
    A = S.copy()
    size = np.ones(n)
    label = [chars.get(i) for i in ids]  # a group's one known character, or None
    allowed = np.array([[a is None or b is None or a == b for b in label] for a in label])
    alive = np.ones(n, dtype=bool)
    tri = np.triu(np.ones((n, n), dtype=bool), 1)
    slot: list = [[k] for k in range(n)]
    while True:
        ok = tri & allowed & alive[:, None] & alive[None, :]
        # groups Gemini calls the same character join on somewhat weaker voice evidence
        same = np.array([[a is not None and a == b for b in label] for a in label])
        bar = np.where(same, min(threshold, SAME_CHARACTER_JOIN), threshold)
        M = np.where(ok & (A >= bar), A, -2.0)
        a, b = np.unravel_index(int(np.argmax(M)), M.shape) if n else (0, 0)
        if M[a, b] <= -2.0:
            break
        A[a] = (A[a] * size[a] + A[b] * size[b]) / (size[a] + size[b])
        A[:, a] = A[a]
        size[a] += size[b]
        alive[b] = False
        slot[a] += slot[b]
        label[a] = label[a] or label[b]
        if label[a] is not None:
            compat = np.array([x is None or x == label[a] for x in label])
            allowed[a] = compat
            allowed[:, a] = compat
    groups = [slot[k] for k in range(n) if alive[k]]

    secs = lambda g: sum(durs.get(ids[k], 0.0) for k in g)  # noqa: E731
    merged_into: dict[int, list] = {}
    changed = True
    while changed and len(groups) > 1:
        changed = False
        for g in sorted(groups, key=secs):
            if secs(g) >= min_audio:
                continue
            others = [o for o in groups if o is not g and compatible(g, o)]
            if not others:
                continue
            cent = X[g].mean(axis=0)
            sims = [float(cent @ X[o].mean(axis=0) / (np.linalg.norm(cent) * np.linalg.norm(X[o].mean(axis=0)) + 1e-9))
                    for o in others]
            # same named character: weaker voice evidence is enough (short / shouted lines)
            same = [bool(names(g)) and names(g) == names(o) for o in others]
            # ...unless a different character's group clearly sounds closer (the guess is suspect)
            rival = max((float(cent @ X[o].mean(axis=0) / (np.linalg.norm(cent) * np.linalg.norm(X[o].mean(axis=0)) + 1e-9))
                         for o in groups if o is not g and not compatible(g, o)), default=-1.0)
            same = [sm and not (rival >= MERGE_MIN_SIM and rival > s) for sm, s in zip(same, sims)]
            rank = [s + (1.0 if sm and s >= SAME_CHARACTER_MIN_SIM else 0.0) for s, sm in zip(sims, same)]
            j = int(np.argmax(rank))
            if sims[j] < (SAME_CHARACTER_MIN_SIM if same[j] else MERGE_MIN_SIM):
                continue  # nobody is close: keep as its own (small) speaker
            target = others[j]
            merged_into.setdefault(id(target), []).append({"lines": [ids[k] for k in g], "similarity": round(sims[j], 3)})
            target += g
            groups.remove(g)
            changed = True
            break

    groups.sort(key=lambda g: min(order.index(ids[k]) for k in g))
    labels, info = {}, []
    for n, g in enumerate(groups, 1):
        name = f"S{n}"
        members = sorted((ids[k] for k in g), key=order.index)
        for i in members:
            labels[i] = name
        within = float(S[np.ix_(g, g)][~np.eye(len(g), dtype=bool)].mean()) if len(g) > 1 else None
        info.append({"speaker": name, "lines": members, "seconds": round(secs(g), 2),
                     "within_similarity": None if within is None else round(within, 3),
                     "merged": merged_into.get(id(g), []), "characters": sorted(names(g))})

    by_name = {s["speaker"]: s for s in info}

    def add(i, spk: str, why: str) -> None:
        s = by_name[spk]
        labels[i] = spk
        s["lines"] = sorted([*s["lines"], i], key=order.index)
        s.setdefault("added", []).append({"line": i, "why": why})

    for i in order:  # too short to embed: place by character
        if i in labels or i in forced or i in manual or i not in chars:
            continue
        fit = [s for s in info if s["characters"] == [chars[i]]]
        if fit:
            add(i, max(fit, key=lambda s: s["seconds"])["speaker"], "too short to compare; placed by character")
    hints = {i: c.lower() for i, c in (hints or {}).items() if c}

    def who(s: dict) -> str | None:
        own = [hints[j] for j in s["lines"] if j in hints and j not in manual and j not in forced]
        return max(sorted(set(own)), key=own.count) if own else None

    for i in [x for x in order if x in manual]:
        fit = [s for s in info if who(s) == manual[i].lower()]
        if fit:
            add(i, max(fit, key=lambda s: s["seconds"])["speaker"], f"manual character {manual[i]}")
    for i in [x for x in order if x in forced]:  # manual speaker_like (may chain)
        t, seen = forced[i], {i}
        while t in forced and t not in seen:
            seen.add(t)
            t = forced[t]
        if t in labels:
            add(i, labels[t], f"speaker_like {forced[i]}")
    return labels, info


def speaker_disagreements(labels: dict, info: list[dict], embs: dict, characters: dict, forced: dict,
                          threshold: float = SPEAKER_THRESHOLD) -> list[dict]:
    """Where the audio grouping and Gemini's character guess (or a manual rule) conflict."""
    known = {i: c for i, c in characters.items() if c and c.strip().lower() != "unknown"}
    low = lambda i: known[i].strip().lower()  # noqa: E731
    cos = lambda a, b: float(np.dot(embs[a], embs[b]) /  # noqa: E731
                             (np.linalg.norm(embs[a]) * np.linalg.norm(embs[b]) + 1e-9))
    out = []
    for i in known:
        if i not in labels or embs.get(i) is None or i in forced:
            continue
        mean_to = {}
        for s in info:
            o = [j for j in s["lines"] if j != i and embs.get(j) is not None and j not in forced]
            if o and (s["speaker"] == labels[i] or len(o) >= 2):  # one stray line is no evidence
                mean_to[s["speaker"]] = float(np.mean([cos(i, j) for j in o]))
        own = mean_to.pop(labels[i], None)
        for spk, sim in mean_to.items():
            chars = next(s["characters"] for s in info if s["speaker"] == spk)
            if chars and low(i) not in chars and sim >= MERGE_MIN_SIM and (own is None or sim > own):
                out.append({"line": i, "type": "voice sounds like another character", "gemini": known[i],
                            "speaker": labels[i], "audio_prefers": spk, "audio_prefers_characters": chars,
                            "similarity": round(sim, 3), "own_similarity": None if own is None else round(own, 3)})
    spread: dict[str, set] = {}
    for i in known:
        if i in labels:
            spread.setdefault(known[i], set()).add(labels[i])
    for c, spks in spread.items():
        if len(spks) > 1:
            out.append({"type": "one character split across voice groups", "gemini": c, "speakers": sorted(spks),
                        "lines": [i for i in known if known[i] == c]})
    for i, t in forced.items():
        if i in known and t in known and low(i) != low(t):
            out.append({"line": i, "type": "speaker_like overrides Gemini", "gemini": known[i], "used": known[t]})
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pairs", help="pairs.json -> cosine similarities")
    ap.add_argument("--embed", help="items.json [{id, path}] -> embeddings")
    ap.add_argument("--out", required=True)
    ap.add_argument("--device", default="cpu", choices=["cpu", "cuda"])
    args = ap.parse_args()
    t = time.time()
    dev = session_device(args.device)
    if args.embed:
        items = json.loads(Path(args.embed).read_text())
        embs = {}
        for it in items:
            e = embed(load16k(it["path"]), args.device)
            embs[str(it["id"])] = None if e is None else [round(float(v), 6) for v in e]
        Path(args.out).write_text(json.dumps({"device": dev, "model": MODEL_NAME, "seconds": round(time.time() - t, 2),
                                              "embs": embs}))
        print(f"[spk] {len(items)} embeddings on {dev} in {time.time() - t:.1f}s", flush=True)
        return
    pairs = json.loads(Path(args.pairs).read_text())
    out = {}
    for p in pairs:
        out[str(p["id"])] = similarity(load16k(p["a"]), load16k(p["b"]), args.device)
    Path(args.out).write_text(json.dumps({"device": dev, "model": MODEL_NAME, "seconds": round(time.time() - t, 2),
                                          "sims": out}, indent=2))
    print(f"[spk] {len(pairs)} pairs on {dev} in {time.time() - t:.1f}s", flush=True)


if __name__ == "__main__":
    main()

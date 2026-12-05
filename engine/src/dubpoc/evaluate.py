"""`uv run evaluate A.mkv B.mkv ...` — compare dub versions line by line against the
original Japanese. Writes output/eval/report.html (+ summary.txt) and prints a summary.

Per dubbed line: timing offsets vs. the Japanese voice (VAD), clarity (Whisper,
WER vs dub_text), leftover Japanese (whisper language ID + vocal-bleed correlation),
voice match (speaker-embedding cosine), loudness vs original, and an advisory
Gemini judge (emotion match, naturalness).
"""

from __future__ import annotations

import argparse
import html
import json
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

import numpy as np

from . import stt

from .paths import COLAB_DIR, DATA_ROOT
from . import evalaudio as ea
from . import mux as muxer
from .songs import parse_range

sys.path.insert(0, str(COLAB_DIR))
import speaker_embed as se  # noqa: E402

OUT = DATA_ROOT / "output" / "eval"
TIMING_FLAG_MS = 150
WER_FLAG = 0.25
PJA_FLAG = 0.30
BLEED_FLAG = 0.20  # ~ -14 dB of the original voice left in
VOICE_FLAG = 0.30
LOUD_FLAG_DB = 4.0
CONSISTENCY_FLAG = 0.40  # an English line this unlike the same speaker's other lines sounds like someone else
JUDGE_FLAG = 2


@dataclass
class Version:
    label: str
    mkv: Path
    report: dict
    report_source: str
    E: np.ndarray = field(repr=False, default=None)
    J: np.ndarray = field(repr=False, default=None)
    V: np.ndarray | None = field(repr=False, default=None)
    vocals_source: str = "none"
    lag_ms: float = 0.0
    metrics: dict[int, dict] = field(default_factory=dict)
    judge_model: str = "-"
    voice_method: str = "-"
    speaker_source: str = "-"
    speakers: dict = field(default_factory=dict)
    jp: int = 0  # stream index of the original Japanese audio
    mkv_offset: float = 0.0  # where this version's audio starts inside its MKV

    @property
    def lines(self) -> list[dict]:
        return self.report["lines"]

    @property
    def dubbed(self) -> list[dict]:
        return [l for l in self.lines if not l.get("skip")]


# ------------------------------------------------------------------ loading
def attachments(mkv: Path, dest: Path) -> dict[str, Path]:
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "t", "-show_entries", "stream_tags=filename",
                            "-of", "csv=p=0", str(mkv)], capture_output=True, text=True).stdout.split()
    if not probe:
        return {}
    dest.mkdir(parents=True, exist_ok=True)
    subprocess.run(["ffmpeg", "-v", "quiet", "-y", "-dump_attachment:t", "", "-i", str(mkv.resolve())],
                   cwd=dest, capture_output=True)  # exits non-zero ("no output file") but dumps
    return {n: dest / n for n in probe if (dest / n).exists()}


def subtitle_lines(mkv: Path) -> list[dict]:
    import pysubs2  # noqa: PLC0415

    srt = subprocess.run(["ffmpeg", "-v", "error", "-i", str(mkv), "-map", "0:s:0", "-f", "srt", "-"],
                         capture_output=True, text=True).stdout
    subs = pysubs2.SSAFile.from_string(srt, format_="srt")
    return [{"id": i, "start": e.start / 1000, "end": e.end / 1000, "duration": (e.end - e.start) / 1000,
             "sub_text": e.plaintext.replace("\n", " "), "dub_text": None, "skip": False}
            for i, e in enumerate(subs, 1)]


def load_version(label: str, mkv: Path, tmp: Path) -> tuple[Version, dict[str, Path]]:
    att = attachments(mkv, tmp / label)
    side = mkv.with_suffix(".report.json")
    if "report.json" in att:
        report, src = json.loads(att["report.json"].read_text()), "embedded in MKV"
    elif side.exists():
        report, src = json.loads(side.read_text()), f"sidecar {side.name}"
    else:
        report, src = {"lines": subtitle_lines(mkv)}, "subtitle track only (no dub script: WER vs subtitle)"
    for l in report["lines"]:
        l.setdefault("duration", l["end"] - l["start"])
    report["lines"] = [l for l in report["lines"] if not l.get("pending")]  # not dubbed yet (partial results)
    report["lines"].sort(key=lambda l: l["start"])
    v = Version(label, mkv, report, src)
    print(f"[{label}] {mkv.name}: {len(v.lines)} lines ({len(v.dubbed)} dubbed), report: {src}")
    v.jp = muxer.original_audio(muxer.probe(mkv), lang=report.get("source_language"))  # there may be other original tracks (an English dub)
    v.E, v.J = ea.decode(mkv, "0:a:0"), ea.decode(mkv, f"0:{v.jp}")
    v.mkv_offset = report.get("mkv_lead_in", 0.0)  # a clip's copied video starts on an earlier keyframe
    if v.mkv_offset:
        a, b = v.mkv_offset, v.mkv_offset + report["duration"]
        v.E, v.J = ea.cut(v.E, a, b), ea.cut(v.J, a, b)
    return v, att


def attach_vocals(versions: list[Version], atts: dict[str, dict[str, Path]], extra: Path | None) -> None:
    """Find separated original vocals: own MKV attachment, else any compatible source
    (same clip: another version, --vocals, or work/results from the last assemble)."""
    pool: list[tuple[str, Path]] = []
    for v in versions:
        if "vocals.flac" in atts[v.label]:
            pool.append((f"embedded in {v.mkv.name}", atts[v.label]["vocals.flac"]))
    if extra:
        pool.append((f"--vocals {extra.name}", extra))
    for wr in sorted((DATA_ROOT / "work" / "clips").glob("*/results/vocals.flac")):
        pool.append((f"{wr.relative_to(DATA_ROOT)} (last assemble of that clip)", wr))
    for v in versions:
        # decoded one at a time (a whole episode is 90 MB); skip sources of another length
        for name, path in sorted(pool, key=lambda x: x[0] != f"embedded in {v.mkv.name}"):
            V = ea.decode(path)
            if abs(len(V) - len(v.J)) > 2 * ea.SR:
                continue
            V = ea.fit(V, len(v.J))
            # the vocals share the report's timeline; the MKV's decoded tracks start ~20 ms late
            # (AAC encoder delay). Line the tracks up with the vocals; they must then correlate
            # clearly with the original mix to count as the same clip
            lag = ea.best_lag(V, v.J)
            J = ea.fit(ea.shift(v.J, -lag), len(v.J))
            c = float(np.corrcoef(V[: ea.SR * 60], J[: ea.SR * 60])[0, 1]) if len(V) > ea.SR else 0
            if c > 0.3:
                v.J, v.E = J, ea.fit(ea.shift(v.E, -lag), len(J))
                v.V, v.vocals_source = V, name if name.startswith("embedded in " + v.mkv.name) else f"shared: {name}"
                break
        if v.V is None:
            v.vocals_source = "none -> VAD/levels on the mixed Japanese/English tracks (less precise)"
        print(f"[{v.label}] original vocals: {v.vocals_source}")


# ------------------------------------------------------------------ per-line metrics
def evaluate_version(v: Version, names: list[str], whisper_repo: str, use_whisper: bool) -> None:
    # line the English track up with the Japanese one (shared background)
    lag = ea.best_lag(v.E, v.J)
    v.E, v.lag_ms = ea.fit(ea.shift(v.E, lag), len(v.J)), lag / ea.SR * 1000
    total = len(v.J) / ea.SR
    jp_sig = v.V if v.V is not None else v.J
    en_sig = (v.E - (v.J - v.V)) if v.V is not None else v.E  # English voice estimate
    t = time.time()
    jp_p, en_p = ea.vad_probs(jp_sig), ea.vad_probs(en_sig)
    print(f"[{v.label}] VAD done ({time.time() - t:.0f}s); track lag {v.lag_ms:+.0f} ms")

    words: list[dict] = []
    if use_whisper:
        t = time.time()
        words = ea.transcribe_words(v.E, whisper_repo, names)
        print(f"[{v.label}] whisper transcription: {len(words)} words ({time.time() - t:.0f}s)")

    worker_sims = any("voice_sim" in l for l in v.dubbed)
    v.voice_method = ("worker GPU: WeSpeaker on clean separated vocals vs clean line" if worker_sims else
                      "Mac CPU: WeSpeaker on " + ("separated vocals vs English-voice estimate" if v.V is not None
                                                  else "mixed tracks (approx., music included)"))
    lines = v.lines
    embs: dict[int, tuple] = {}
    dubbed_starts = [l["start"] for l in v.dubbed]
    for k, ln in enumerate(lines):
        if ln.get("skip"):
            continue
        prev_end = lines[k - 1]["end"] if k else 0.0
        next_start = lines[k + 1]["start"] if k + 1 < len(lines) else total
        next_dub = next((s for s in dubbed_starts if s > ln["start"] + 1e-3), total)
        ja, jb = max(ln["start"] - 0.25, prev_end), min(ln["end"] + 0.25, next_start)
        place = ln.get("place", ln["start"])  # newer workers place English at the Japanese voice start
        ea_, eb = max(min(ln["start"], place) - 0.05, prev_end), next_start
        placed_end = place + ln["final_len"] if ln.get("final_len") else None
        if k + 1 >= len(lines):
            eb = min(ln["end"] + 1.5, total)
        if placed_end:  # worker report says where the English line ends: don't listen past it
            eb = min(placed_end + 0.1, next_dub) if placed_end > eb else min(eb, placed_end + 0.3)
        m: dict = {"window": [round(ea_, 2), round(eb, 2)]}

        js, es = ea.speech_span(jp_p, ja, jb), ea.speech_span(en_p, ea_, eb)
        m["jp_span"] = js and [round(js[0], 3), round(js[1], 3)]
        m["en_span"] = es and [round(es[0], 3), round(es[1], 3)]
        if js and es:
            m["start_off_ms"] = round((es[0] - js[0]) * 1000)
            m["end_off_ms"] = round((es[1] - js[1]) * 1000)

        if use_whisper:
            probs = ea.language_probs(ea.cut(v.E, ea_, eb), whisper_repo)
            m["p_ja"], m["p_en"] = round(probs.get("ja", 0.0), 3), round(probs.get("en", 0.0), 3)

        if v.V is not None and js:
            a, b = max(js[0], ln["start"]), min(js[1], ln["end"])
            m["bleed"] = None if b - a < 0.2 else round(ea.bleed(ea.cut(v.E, a, b), ea.cut(v.V, a, b)) or 0, 3)

        je = se.embed(ea.cut(jp_sig, *js)) if js else None
        ee = se.embed(ea.cut(en_sig, *es)) if es else None
        embs[ln["id"]] = (je, ee, (js[1] - js[0]) if js else 0.0)
        if "voice_sim" in ln:
            m["voice_sim"] = ln["voice_sim"]
        elif je is not None and ee is not None:
            m["voice_sim"] = round(float(je @ ee), 3)

        if js and es:
            jd, ed = ea.db(ea.cut(jp_sig, *js)), ea.db(ea.cut(en_sig, *es))
            if jd is not None and ed is not None:
                m["loud_delta_db"] = round(ed - jd, 1)
        v.metrics[ln["id"]] = m

    if use_whisper:
        assign_words(v, words)
    speaker_consistency(v, embs)


def speaker_consistency(v: Version, embs: dict[int, tuple]) -> None:
    """Speaker per line (worker's voice-bank grouping if the report has it, else the
    same clustering run here on the original Japanese voices), then for each line:
    mean cosine of its English voice to the same speaker's other English lines
    (and the same for the original Japanese lines, as a baseline)."""
    ids = [l["id"] for l in v.dubbed if l["id"] in embs]
    if any(l.get("speaker") for l in v.dubbed):
        labels = {l["id"]: l["speaker"] for l in v.dubbed if l.get("speaker")}
        v.speaker_source = "worker voice-bank grouping (report.json)"
    else:
        labels, _ = se.cluster_speakers({i: embs[i][0] for i in ids}, {i: embs[i][2] for i in ids}, ids)
        v.speaker_source = "clustered by the evaluator on the original " + (
            "separated vocals" if v.V is not None else "mixed audio (approx.)")
    groups: dict[str, list[int]] = {}
    for i in ids:
        if i in labels:
            groups.setdefault(labels[i], []).append(i)
            v.metrics[i]["speaker"] = labels[i]
    v.speakers = {}
    for spk, members in groups.items():
        en_c, jp_c = [], []
        for i in members:
            others = [j for j in members if j != i]
            if not others:
                continue
            for which, acc, key in ((1, en_c, "consistency"), (0, jp_c, "jp_consistency")):
                e = embs[i][which]
                sims = [float(e @ embs[j][which]) for j in others if e is not None and embs[j][which] is not None]
                if sims:
                    v.metrics[i][key] = round(float(np.mean(sims)), 3)
                    acc.append(v.metrics[i][key])
        v.speakers[spk] = {"lines": members, "consistency": round(float(np.mean(en_c)), 3) if en_c else None,
                           "jp_consistency": round(float(np.mean(jp_c)), 3) if jp_c else None}


def assign_words(v: Version, words: list[dict]) -> None:
    """Give every transcribed word to exactly one dubbed line: the one whose English
    voice span (or listening window) it overlaps most, else the nearest within 0.4 s.
    Whisper word times blur at boundaries, so a midpoint-in-window test double-counts."""
    spans = {}
    for ln in v.dubbed:
        m = v.metrics[ln["id"]]
        spans[ln["id"]] = tuple(m["en_span"]) if m.get("en_span") else tuple(m["window"])
    heard: dict[int, list[str]] = {lid: [] for lid in spans}
    for w in words:
        a, b = w["start"], max(w["end"], w["start"] + 0.02)
        best, best_ov, best_dist = None, 0.0, 1e9
        for lid, (s0, s1) in spans.items():
            ov = min(b, s1) - max(a, s0)
            dist = 0.0 if ov > 0 else min(abs(a - s1), abs(s0 - b))
            if ov > best_ov or (best_ov == 0 and ov <= 0 and dist < best_dist):
                best, best_ov, best_dist = lid, max(ov, 0.0), dist
        if best is not None and (best_ov > 0 or best_dist <= 0.4):
            heard[best].append(w["word"])
    for ln in v.dubbed:
        m = v.metrics[ln["id"]]
        m["heard"] = " ".join(heard[ln["id"]])
        ref, hw = ea.normalize(ln.get("dub_text") or ln["sub_text"]), ea.normalize(m["heard"])
        if ref:
            m["errors"], m["ref_words"] = ea.word_errors(ref, hw), len(ref)
            m["wer"] = round(m["errors"] / len(ref), 3)


def issues(m: dict) -> tuple[float, list[str]]:
    bad, out = 0.0, []
    so, eo = m.get("start_off_ms"), m.get("end_off_ms")
    if so is not None:
        worst = max(abs(so), abs(eo))
        if worst > TIMING_FLAG_MS:
            bad += min(3, (worst - TIMING_FLAG_MS) / TIMING_FLAG_MS + 0.5)
            out.append(f"timing {so:+d}/{eo:+d} ms")
    elif "en_span" in m:
        bad += 1
        out.append("no voice detected" if not m.get("en_span") else "no Japanese voice detected")
    if (w := m.get("wer")) is not None and w > WER_FLAG:
        bad += min(3, 3 * w)
        out.append(f"WER {w:.0%}")
    if (m.get("p_ja") or 0) > PJA_FLAG or (m.get("bleed") or 0) > BLEED_FLAG:
        bad += 2
        out.append("Japanese left in")
    if (s := m.get("voice_sim")) is not None and s < VOICE_FLAG:
        bad += (VOICE_FLAG - s) * 4
        out.append(f"voice sim {s:.2f}")
    if (c := m.get("consistency")) is not None and c < CONSISTENCY_FLAG:
        bad += (CONSISTENCY_FLAG - c) * 4
        out.append(f"inconsistent voice {c:.2f} ({m.get('speaker')})")
    if (d := m.get("loud_delta_db")) is not None and abs(d) > LOUD_FLAG_DB:
        bad += min(2, (abs(d) - LOUD_FLAG_DB) / LOUD_FLAG_DB + 0.3)
        out.append(f"loudness {d:+.1f} dB")
    j = m.get("judge") or {}
    if j and min(j["emotion_match"], j["naturalness"]) <= JUDGE_FLAG:
        bad += (5 - min(j["emotion_match"], j["naturalness"])) / 2
        out.append(f"judge E{j['emotion_match']}/N{j['naturalness']}")
    return round(bad, 2), out


def overall(v: Version, ids: set[int] | None = None) -> dict:
    ms = [v.metrics[l["id"]] for l in v.dubbed if l["id"] in v.metrics and (ids is None or l["id"] in ids)]
    vals = lambda k: [m[k] for m in ms if m.get(k) is not None]  # noqa: E731
    so, eo = vals("start_off_ms"), vals("end_off_ms")
    timed = [m for m in ms if m.get("start_off_ms") is not None]
    errs, refw = sum(vals("errors")), sum(vals("ref_words"))
    judged = [m["judge"] for m in ms if m.get("judge")]
    return {
        "lines": len(ms),
        "start_abs_ms": round(float(np.mean(np.abs(so)))) if so else None,
        "end_abs_ms": round(float(np.mean(np.abs(eo)))) if eo else None,
        "timing_ok_pct": round(100 * sum(max(abs(m["start_off_ms"]), abs(m["end_off_ms"])) <= TIMING_FLAG_MS
                                         for m in timed) / len(timed)) if timed else None,
        "wer": round(errs / refw, 3) if refw else None,
        "jp_left": sum((m.get("p_ja") or 0) > PJA_FLAG or (m.get("bleed") or 0) > BLEED_FLAG for m in ms),
        "voice_sim": round(float(np.mean(vals("voice_sim"))), 3) if vals("voice_sim") else None,
        "loud_abs_db": round(float(np.mean(np.abs(vals("loud_delta_db")))), 1) if vals("loud_delta_db") else None,
        "emotion": round(float(np.mean([j["emotion_match"] for j in judged])), 2) if judged else None,
        "natural": round(float(np.mean([j["naturalness"] for j in judged])), 2) if judged else None,
        "consistency": round(float(np.mean(vals("consistency"))), 3) if vals("consistency") else None,
        "jp_consistency": round(float(np.mean(vals("jp_consistency"))), 3) if vals("jp_consistency") else None,
        "speakers": len(v.speakers),
        "flagged": sum(bool(m["issues"]) for m in ms),
        "judge_spread": judge_spread(judged),
    }


def judge_spread(judged: list[dict]) -> str | None:
    """Warn when the judge gives (almost) everything the same score: it isn't discriminating."""
    if len(judged) < 5:
        return None
    for k in ("emotion_match", "naturalness"):
        vals = [j[k] for j in judged]
        top = max(set(vals), key=vals.count)
        if vals.count(top) / len(vals) >= 0.85:
            return f"low discrimination: {vals.count(top)}/{len(vals)} lines got {k}={top}; treat judge scores as weak"
    return None


SCENE_S = 120.0
SCENE_COLS = ("lines", "timing_ok_pct", "start_abs_ms", "end_abs_ms", "wer", "jp_left", "voice_sim", "consistency",
              "loud_abs_db", "flagged")


def scenes(v: Version) -> list[tuple[float, float, dict]]:
    """Scores per ~2 minutes (long recordings only)."""
    total = len(v.J) / ea.SR
    if total <= 2 * SCENE_S:
        return []
    out = []
    for a in np.arange(0, total, SCENE_S):
        ids = {l["id"] for l in v.dubbed if a <= l["start"] < a + SCENE_S}
        out.append((float(a), min(float(a + SCENE_S), total), overall(v, ids)))
    return out


def mmss(t: float) -> str:
    return f"{int(t // 60)}:{int(t % 60):02d}"


def window_version(v: Version, a: float, b: float) -> Version | None:
    """The part of a version inside episode time a-b, as a version of its own (None if it
    doesn't cover the window)."""
    off = v.report.get("start") or 0.0
    x, y = a - off, b - off
    total = len(v.J) / ea.SR
    end = v.report["dub_end"] if v.report.get("partial") else total
    if x < -1 or y > end + 1:
        return None
    lines = [{**l, **{k: l[k] - x for k in ("start", "end", "place", "place_end") if l.get(k) is not None}}
             for l in v.lines if x <= (l["start"] + l["end"]) / 2 < y]
    for l in lines:
        l["start"] = max(0.0, l["start"])
    w = Version(v.label, v.mkv, {**v.report, "lines": lines, "start": a, "duration": b - a}, v.report_source,
                ea.cut(v.E, max(0, x), y), ea.cut(v.J, max(0, x), y),
                None if v.V is None else ea.cut(v.V, max(0, x), y), v.vocals_source)
    w.mkv_offset, w.jp = v.mkv_offset + max(0.0, x), v.jp
    return w


METRIC_ROWS = [  # key, label, format, better ("low"/"high")
    ("lines", "Dubbed lines", "{}", None),
    ("timing_ok_pct", f"Lines within ±{TIMING_FLAG_MS} ms (start & end)", "{}%", "high"),
    ("start_abs_ms", "Mean |start offset|", "{} ms", "low"),
    ("end_abs_ms", "Mean |end offset|", "{} ms", "low"),
    ("wer", "Word error rate (whisper vs script)", "{:.1%}", "low"),
    ("jp_left", "Lines with Japanese left in", "{}", "low"),
    ("voice_sim", "Voice match (speaker cosine)", "{:.3f}", "high"),
    ("consistency", "Voice consistency (same speaker, English)", "{:.3f}", "high"),
    ("jp_consistency", "  baseline: same speaker, original Japanese", "{:.3f}", None),
    ("speakers", "Speakers found", "{}", None),
    ("loud_abs_db", "Mean |loudness Δ| vs original", "{} dB", "low"),
    ("emotion", "AI judge: emotion match (1-5)", "{:.2f}", "high"),
    ("natural", "AI judge: naturalness (1-5)", "{:.2f}", "high"),
    ("flagged", "Lines with any flag", "{}", "low"),
]


def fmt(val, f: str) -> str:
    return "n/a" if val is None else f.format(val)


# ------------------------------------------------------------------ alignment across versions
def clusters(versions: list[Version]) -> list[dict]:
    items = sorted(((l["start"], l["end"], v.label, l) for v in versions for l in v.lines), key=lambda x: x[0])
    rows: list[dict] = []
    for s, e, label, l in items:
        if rows:
            r = rows[-1]
            ov = min(e, r["end"]) - max(s, r["start"])
            if ov > 0.3 * min(e - s, r["end"] - r["start"]):
                r["end"] = max(r["end"], e)
                r["by"].setdefault(label, []).append(l)
                continue
        rows.append({"start": s, "end": e, "by": {label: [l]}})
    return rows


# ------------------------------------------------------------------ output
def plain_summary(versions: list[Version], ov: dict[str, dict], meta: dict, worst: dict[str, list]) -> str:
    labels = [v.label for v in versions]
    w = max(len(r[1]) for r in METRIC_ROWS) + 2
    lines = [f"Dub evaluation — {meta['window']} — {datetime.now():%Y-%m-%d %H:%M}",
             "Versions: " + "; ".join(f"{v.label} = {v.mkv.name}" for v in versions), ""]
    lines.append(" " * w + "".join(f"{l:>10}" for l in labels))
    for key, label, f, _ in METRIC_ROWS:
        lines.append(f"{label:<{w}}" + "".join(f"{fmt(ov[l][key], f):>10}" for l in labels))
    for v in versions:
        if sc := scenes(v):
            lines += ["", f"Per scene, {v.label}:", f"  {'time':<13}" + "".join(f"{k[:11]:>13}" for k in SCENE_COLS)]
            f = {k: x for k, _, x, _ in METRIC_ROWS}
            for a, b, o in sc:
                lines.append(f"  {mmss(a)}-{mmss(b):<8}" + "".join(f"{fmt(o[k], f[k]) if o['lines'] else '-':>13}" for k in SCENE_COLS))
    for v in versions:
        lines.append("")
        lines.append(f"Worst lines in {v.label}:")
        for ln, m in worst[v.label]:
            lines.append(f"  #{ln['id']} [{ln['start']:.1f}s] \"{ln.get('dub_text') or ln['sub_text']}\" — {', '.join(m['issues'])}")
        if not worst[v.label]:
            lines.append("  (no flagged lines)")
    for v in versions:
        if ov[v.label].get("judge_spread"):
            lines.append(f"Judge warning ({v.label}): {ov[v.label]['judge_spread']}")
    lines += ["", "Data: " + "; ".join(f"{v.label}: report {v.report_source.split(' (')[0]}, vocals "
                                      f"{'separated' if v.V is not None else 'mix fallback'}, judge {v.judge_model}"
                                      for v in versions),
              f"Flags: timing>{TIMING_FLAG_MS}ms, WER>{WER_FLAG:.0%}, p(ja)>{PJA_FLAG} or bleed>{BLEED_FLAG}, "
              f"voice<{VOICE_FLAG}, |loud|>{LOUD_FLAG_DB}dB, judge<={JUDGE_FLAG}. AI judge is advisory (1 fps video, no lip-sync judgment)."]
    return "\n".join(lines)


def chip(text: str, level: str = "") -> str:
    return f'<span class="chip {level}">{html.escape(text)}</span>'


def metric_chips(m: dict) -> str:
    c = []
    so, eo = m.get("start_off_ms"), m.get("end_off_ms")
    if so is not None:
        bad = max(abs(so), abs(eo)) > TIMING_FLAG_MS
        c.append(chip(f"start {so:+d} / end {eo:+d} ms", "bad" if bad else "ok"))
    else:
        c.append(chip("timing n/a", "na"))
    if (w := m.get("wer")) is not None:
        c.append(chip(f"WER {w:.0%}", "bad" if w > WER_FLAG else "ok"))
    pj, bl = m.get("p_ja"), m.get("bleed")
    if pj is not None or bl is not None:
        txt = " · ".join(x for x in (f"p(ja) {pj:.2f}" if pj is not None else "", f"bleed {bl:.2f}" if bl is not None else "") if x)
        c.append(chip(txt, "bad" if (pj or 0) > PJA_FLAG or (bl or 0) > BLEED_FLAG else "ok"))
    if m.get("speaker"):
        cons = m.get("consistency")
        c.append(chip(f"{m['speaker']}" + (f" · consistency {cons:.2f}" if cons is not None else ""),
                      "bad" if cons is not None and cons < CONSISTENCY_FLAG else ""))
    if (s := m.get("voice_sim")) is not None:
        c.append(chip(f"voice {s:.2f}", "bad" if s < VOICE_FLAG else "ok"))
    else:
        c.append(chip("voice n/a", "na"))
    if (d := m.get("loud_delta_db")) is not None:
        c.append(chip(f"loud {d:+.1f} dB", "bad" if abs(d) > LOUD_FLAG_DB else "ok"))
    if j := m.get("judge"):
        lvl = "bad" if min(j["emotion_match"], j["naturalness"]) <= JUDGE_FLAG else "ok"
        c.append(chip(f"judge E{j['emotion_match']} N{j['naturalness']}", lvl))
    return "".join(c)


def line_cell(v: Version, lns: list[dict] | None) -> str:
    if not lns:
        return '<td class="empty">—</td>'
    parts = []
    for ln in lns:
        if ln.get("skip"):
            parts.append(f'<div class="ln"><span class="id">#{ln["id"]}</span> <em>kept original</em> '
                         f'<span class="muted">{html.escape(ln["sub_text"])}</span></div>')
            continue
        m = v.metrics.get(ln["id"], {})
        dub = ln.get("dub_text") or ln["sub_text"]
        heard = m.get("heard")
        heard_html = f'<div class="heard">heard: “{html.escape(heard)}”</div>' if heard is not None else ""
        note = (m.get("judge") or {}).get("note")
        note_html = f'<div class="note">{html.escape(note)}</div>' if note else ""
        parts.append(f'<div class="ln"><span class="id">#{ln["id"]}</span> “{html.escape(dub)}”{heard_html}'
                     f'<div class="chips">{metric_chips(m)}</div>{note_html}</div>')
    return "<td>" + "".join(parts) + "</td>"


def write_html(path: Path, versions: list[Version], ov: dict[str, dict], meta: dict, worst: dict[str, list],
               summary: str) -> None:
    labels = [v.label for v in versions]
    # overall table with best value marked
    rows = []
    for key, label, f, better in METRIC_ROWS:
        vals = [ov[l][key] for l in labels]
        best = None
        if better and len(labels) > 1 and all(x is not None for x in vals) and len(set(vals)) > 1:
            best = (min if better == "low" else max)(vals)
        cells = "".join(f'<td class="{"best" if x == best and best is not None else ""}">{fmt(x, f)}</td>' for x in vals)
        rows.append(f"<tr><th>{html.escape(label)}</th>{cells}</tr>")
    overall_tbl = (f'<table class="overall"><thead><tr><th></th>{"".join(f"<th>{l}</th>" for l in labels)}</tr></thead>'
                   f"<tbody>{''.join(rows)}</tbody></table>")

    worst_html = ""
    for v in versions:
        items = "".join(f'<li><b>#{ln["id"]}</b> <span class="muted">{ln["start"]:.1f}s</span> '
                        f'“{html.escape(ln.get("dub_text") or ln["sub_text"])}” — {html.escape(", ".join(m["issues"]))}</li>'
                        for ln, m in worst[v.label]) or "<li>No flagged lines.</li>"
        worst_html += f'<div class="worst"><h3>{v.label}</h3><ol>{items}</ol></div>'

    body_rows = []
    for r in clusters(versions):
        texts = list(dict.fromkeys(l["sub_text"] for lns in r["by"].values() for l in lns))
        texts = [t for t in texts if not any(t != o and t.lstrip("-") in o for o in texts)]  # drop split parts
        orig = " / ".join(texts)
        tcol = f'<td class="t">{r["start"]:.2f}–{r["end"]:.2f}s</td><td class="orig">{html.escape(orig)}</td>'
        body_rows.append("<tr>" + tcol + "".join(line_cell(v, r["by"].get(v.label)) for v in versions) + "</tr>")
    line_tbl = (f'<table class="lines"><thead><tr><th>Time</th><th>Original subtitle</th>'
                f'{"".join(f"<th>{l}</th>" for l in labels)}</tr></thead><tbody>{"".join(body_rows)}</tbody></table>')

    spk_html = ""
    for v in versions:
        rows_s = "".join(f"<tr><td>{k}</td><td>{', '.join(f'#{i}' for i in d['lines'])}</td>"
                         f"<td>{fmt(d['consistency'], '{:.3f}')}</td><td>{fmt(d['jp_consistency'], '{:.3f}')}</td></tr>"
                         for k, d in v.speakers.items())
        spk_html += (f'<div class="worst"><h3>{v.label}</h3><p class="muted adv">{html.escape(v.speaker_source)}</p>'
                     f'<table><thead><tr><th>Speaker</th><th>Lines</th><th>English consistency</th>'
                     f'<th>Japanese baseline</th></tr></thead><tbody>{rows_s}</tbody></table></div>')
    scene_html = ""
    for v in versions:
        if sc := scenes(v):
            lab = {k: (n, x) for k, n, x, _ in METRIC_ROWS}
            head = "".join(f"<th>{html.escape(lab[k][0])}</th>" for k in SCENE_COLS)
            body = "".join(f"<tr><th>{mmss(a)}–{mmss(b)}</th>" + "".join(
                f"<td>{fmt(o[k], lab[k][1]) if o['lines'] else '–'}</td>" for k in SCENE_COLS) + "</tr>" for a, b, o in sc)
            scene_html += (f"<h3>{v.label}</h3><table class='overall'><thead><tr><th>Scene</th>{head}</tr></thead>"
                           f"<tbody>{body}</tbody></table>")
    if scene_html:
        scene_html = "<h2>Per scene (2 minutes)</h2><div style='overflow:auto'>" + scene_html + "</div>"
    sources = "".join(
        f"<li><b>{v.label}</b> = {html.escape(v.mkv.name)} — report: {html.escape(v.report_source)}; "
        f"original vocals: {html.escape(v.vocals_source)}; English/Japanese track lag {v.lag_ms:+.0f} ms; "
        f"voice match: {html.escape(v.voice_method)}; AI judge: {html.escape(v.judge_model)}</li>" for v in versions)

    judge_warn = "".join(f'<p class="warn">AI judge warning ({v.label}): {html.escape(ov[v.label]["judge_spread"])}</p>'
                         for v in versions if ov[v.label].get("judge_spread"))
    page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Dub evaluation — {html.escape(meta['window'])}</title>
<style>
:root {{ --bg:#fbfbfa; --fg:#1d1d1f; --muted:#6e6e73; --line:#e3e3e0; --card:#fff;
        --ok:#e7f4ea; --okfg:#1e6b34; --bad:#fde8e6; --badfg:#a1281b; --na:#efefed; --best:#dff0ff; }}
@media (prefers-color-scheme: dark) {{ :root {{ --bg:#141414; --fg:#ececec; --muted:#9a9a9f; --line:#2c2c2e;
        --card:#1c1c1e; --ok:#16301e; --okfg:#8fd6a3; --bad:#3a1a17; --badfg:#ff9b8f; --na:#2a2a2c; --best:#14304a; }} }}
* {{ box-sizing:border-box }}
body {{ margin:0; font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif; background:var(--bg); color:var(--fg); }}
main {{ max-width:1400px; margin:0 auto; padding:32px 24px 64px; }}
h1 {{ font-size:22px; margin:0 0 4px }} h2 {{ font-size:16px; margin:36px 0 10px }} h3 {{ font-size:14px; margin:0 0 6px }}
.muted {{ color:var(--muted) }}
table {{ border-collapse:collapse; background:var(--card); border:1px solid var(--line); border-radius:8px; overflow:hidden }}
th, td {{ padding:8px 12px; border-bottom:1px solid var(--line); text-align:left; vertical-align:top }}
thead th {{ font-weight:600; background:var(--na) }}
.overall td {{ text-align:right; font-variant-numeric:tabular-nums; min-width:90px }}
.overall td.best {{ background:var(--best); font-weight:600 }}
.lines {{ width:100% }} .lines td.t {{ white-space:nowrap; color:var(--muted); font-variant-numeric:tabular-nums }}
.lines td.orig {{ max-width:260px }} .lines td.empty {{ color:var(--muted) }}
.ln + .ln {{ margin-top:10px; padding-top:10px; border-top:1px dashed var(--line) }}
.id {{ color:var(--muted); font-size:12px }}
.heard {{ color:var(--muted); font-size:12px }} .note {{ font-size:12px; margin-top:3px }}
.chips {{ margin-top:4px; display:flex; flex-wrap:wrap; gap:4px }}
.chip {{ font-size:11.5px; padding:1px 7px; border-radius:10px; background:var(--na); white-space:nowrap; font-variant-numeric:tabular-nums }}
.chip.ok {{ background:var(--ok); color:var(--okfg) }} .chip.bad {{ background:var(--bad); color:var(--badfg); font-weight:600 }}
.worstwrap {{ display:flex; gap:24px; flex-wrap:wrap }} .worst {{ flex:1; min-width:320px; background:var(--card);
  border:1px solid var(--line); border-radius:8px; padding:12px 16px }} .worst ol {{ margin:0; padding-left:20px }}
pre {{ background:var(--card); border:1px solid var(--line); border-radius:8px; padding:14px; overflow:auto; font-size:12.5px }}
button {{ font:inherit; padding:5px 12px; border-radius:6px; border:1px solid var(--line); background:var(--card); color:var(--fg); cursor:pointer }}
ul.src li {{ margin-bottom:4px }}
.warn {{ background:var(--bad); color:var(--badfg); padding:8px 12px; border-radius:6px; font-size:13px }} .adv {{ font-size:12.5px }}
</style></head><body><main>
<h1>Dub evaluation</h1>
<div class="muted">{html.escape(meta['window'])} · generated {datetime.now():%Y-%m-%d %H:%M} · {len(versions)} version(s)</div>

<h2>Overall</h2>{overall_tbl}
{judge_warn}
<p class="muted adv">Best value per row highlighted. Timing compares the English voice start/end with the Japanese
voice start/end detected inside each subtitle slot. The AI judge is advisory: Gemini samples video at ~1 fps and was
told not to judge lip sync or timing.</p>

<h2>Worst 5 lines</h2><div class="worstwrap">{worst_html}</div>

<h2>Speakers &amp; voice consistency</h2><div class="worstwrap">{spk_html}</div>
<p class="muted adv">Consistency = mean speaker-embedding cosine between a line and the same speaker's other lines.
The Japanese baseline shows how consistent the real actor is (shouting, whispering and short lines lower it).</p>

{scene_html}

<h2>Line by line</h2>{line_tbl}

<h2>Copyable summary</h2>
<button onclick="navigator.clipboard.writeText(document.getElementById('sum').innerText).then(()=>{{this.textContent='Copied'}})">Copy</button>
<pre id="sum">{html.escape(summary)}</pre>

<h2>Data sources &amp; method</h2>
<ul class="src">{sources}</ul>
<ul class="muted adv">
<li>Timing: Silero VAD on the separated original vocals (or the mixed Japanese track when no vocals are available) and on
the English voice (English track minus the original background when vocals are available, else the English track).
Flag if start or end differs by more than {TIMING_FLAG_MS} ms.</li>
<li>Clarity: Whisper ({html.escape(ea.WHISPER_REPO)}, {stt.label()}) transcription of the English track; words assigned to lines by
time; WER vs dub_text after normalising case, punctuation, contractions and stammers. Character names are given to
whisper as a hint.</li>
<li>Leftover Japanese: whisper language-ID probability of Japanese in each dubbed line's window, plus (with separated
vocals) the least-squares gain of the original voice inside the English track.</li>
<li>Voice match: cosine similarity of WeSpeaker ResNet34 speaker embeddings (same speaker ≈ 0.4–0.8, different ≈ 0).</li>
<li>Speakers: the worker's voice-bank grouping when the report has it, otherwise the same clustering
(WeSpeaker embeddings, average linkage) run here on the original Japanese voices. Check the grouping in the table.</li>
<li>Loudness: RMS level of the English voice vs the original voice over their detected speech spans.</li>
</ul>
</main></body></html>"""
    path.write_text(page)


# ------------------------------------------------------------------ main
def run(versions: list[Version], args, out: Path, use_judge: bool) -> str:
    out.mkdir(parents=True, exist_ok=True)
    names = ea.proper_nouns([l.get("dub_text") or l["sub_text"] for v in versions for l in v.lines])
    for v in versions:
        evaluate_version(v, names, args.whisper_model, not args.no_whisper)
        v.judge_model = "skipped"
    if use_judge:
        from .llm import gemini_key  # noqa: PLC0415

        if not gemini_key():  # the AI judge watches video: only Gemini can (M7d: other providers skip it)
            print("AI judge skipped: it needs a Gemini key (the other checks still run)")
            use_judge = False
    if use_judge:
        from .evaljudge import judge, small_clip  # noqa: PLC0415

        cache = OUT / "cache"
        cache.mkdir(parents=True, exist_ok=True)
        for v in versions:
            t = time.time()
            orig, dub = (small_clip(v.mkv, n, cache, v.mkv_offset, len(v.J) / ea.SR)
                         for n in (f"0:{v.jp}", "0:a:0"))
            print(f"[{v.label}] AI judge: clips {orig.stat().st_size / 1e6:.1f} + {dub.stat().st_size / 1e6:.1f} MB ...")
            res, v.judge_model = judge(orig, dub, v.lines, cache)
            for lid, j in res.items():
                if lid in v.metrics:
                    v.metrics[lid]["judge"] = j
            print(f"[{v.label}] AI judge: {len(res)} lines via {v.judge_model} ({time.time() - t:.0f}s)")
    for v in versions:
        for m in v.metrics.values():
            m["badness"], m["issues"] = issues(m)
    ov = {v.label: overall(v) for v in versions}
    worst = {v.label: sorted(((l, v.metrics[l["id"]]) for l in v.dubbed if v.metrics.get(l["id"], {}).get("issues")),
                             key=lambda x: -x[1]["badness"])[:5] for v in versions}
    r0 = versions[0].report
    s = r0.get("start")
    meta = {"window": f"{mmss(s)}–{mmss(s + r0['duration'])} ({r0['duration']:g} s)"
            if s is not None and r0.get("duration") else versions[0].mkv.name}
    summary = plain_summary(versions, ov, meta, worst)
    write_html(out / "report.html", versions, ov, meta, worst, summary)
    (out / "summary.txt").write_text(summary + "\n")
    (out / "metrics.json").write_text(json.dumps(
        {v.label: {"mkv": str(v.mkv), "overall": ov[v.label], "scenes": [[a, b, o] for a, b, o in scenes(v)],
                   "lines": {str(k): m for k, m in v.metrics.items()}}
         for v in versions}, ensure_ascii=False, indent=1, default=float))
    rp = out / "report.html"
    shown = rp.relative_to(DATA_ROOT) if rp.is_relative_to(DATA_ROOT) else rp
    print("\n" + summary + f"\n\nReport: {shown}\nOpen it:  open {shown}\n")
    return summary


def main() -> None:
    ap = argparse.ArgumentParser(prog="evaluate", description="Compare dub versions line by line.")
    ap.add_argument("mkvs", nargs="+", help="dubbed MKVs, optionally label=path (default labels v1, v2, ...)")
    ap.add_argument("--window", action="append", default=[], metavar="MM:SS-MM:SS",
                    help="evaluate only this episode time range; repeatable. Clip MKVs and full-episode MKVs that "
                         "cover it are compared on the same lines")
    ap.add_argument("--vocals", type=Path, help="separated original vocals for this clip (wav/flac)")
    ap.add_argument("--no-judge", action="store_true", help="skip the Gemini judge")
    ap.add_argument("--judge", action="store_true", help="with --window: run the Gemini judge even on full-episode MKVs")
    ap.add_argument("--no-whisper", action="store_true", help="skip transcription/WER/language ID")
    ap.add_argument("--whisper-model", default=ea.WHISPER_REPO)
    ap.add_argument("--out", type=Path, default=OUT)
    args = ap.parse_args()

    specs = []
    for i, s in enumerate(args.mkvs, 1):
        label, _, p = s.partition("=") if "=" in s and not Path(s).exists() else (f"v{i}", "", s)
        path = Path(p).expanduser().resolve()
        if not path.exists():
            sys.exit(f"Not found: {path}")
        specs.append((label, path))
    try:
        windows = [parse_range(w) for w in args.window]
    except ValueError as e:
        sys.exit(str(e))
    tmp, t0 = Path(tempfile.mkdtemp(prefix="dubeval_")), time.time()
    versions, atts = [], {}
    for label, path in specs:
        v, att = load_version(label, path, tmp)
        versions.append(v)
        atts[label] = att
    attach_vocals(versions, atts, args.vocals)
    long = any(len(v.J) / ea.SR > 300 for v in versions)
    if args.judge and not windows and long:
        sys.exit("The AI judge runs on chosen windows only for full episodes: add --window MM:SS-MM:SS.")
    use_judge = not args.no_judge and (args.judge or not long)
    if long and not args.judge:
        print("AI judge: off for full episodes (use --judge with --window)")
    if windows:
        for a, b in windows:
            ws = [w for v in versions if (w := window_version(v, a, b))]
            for v in versions:
                if v.label not in {w.label for w in ws}:
                    print(f"[{v.label}] {v.mkv.name} does not cover {mmss(a)}-{mmss(b)}; left out")
            if ws:
                print(f"\n===== window {mmss(a)}-{mmss(b)} =====")
                run(ws, args, args.out / f"window_{mmss(a)}_{mmss(b)}".replace(":", ""), use_judge)
    else:
        run(versions, args, args.out, use_judge)
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"Done in {time.time() - t0:.0f}s")


if __name__ == "__main__":
    main()

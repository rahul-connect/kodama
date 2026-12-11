"""Step 1 (Mac): cut clip, clean subtitles, adapt dub script, build output/job.zip."""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import re
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

from .paths import COLAB_DIR, DATA_ROOT
from . import glossary, mux, songs, stt, subtitles
from .clips import clip_dir, clip_id
from .drive import drive_dir
from . import characters, llm, speaker_resolve
from .adapt import adapt_lines, load_script, save_script, apply_overrides, apply_rewrites, mark_chants, budget_problem, pending_batches, word_budget, word_count

sys.path.insert(0, str(COLAB_DIR))
import vad  # noqa: E402  (shared Silero VAD, also used by the Colab worker)

MIN_TARGET = 0.3

VIDEO_EXTS = (".mkv", ".mp4", ".avi", ".mov", ".webm", ".m4v")
INPUT = DATA_ROOT / "input"
WORK = DATA_ROOT / "work"
OUTPUT = DATA_ROOT / "output"


def parse_time(t: str) -> float:
    parts = [float(p) for p in t.split(":")]
    secs = 0.0
    for p in parts:
        secs = secs * 60 + p
    return secs


def require_ffmpeg() -> None:
    for tool in ("ffmpeg", "ffprobe"):
        if shutil.which(tool) is None:
            sys.exit(f"'{tool}' not found. Install it with:  brew install ffmpeg")


def find_video(arg: str | None) -> Path:
    if arg:
        p = Path(arg).expanduser()
        p = p if p.is_absolute() else (Path.cwd() / p)
        if not p.exists():
            sys.exit(f"Video not found: {p}")
        return p.resolve()
    vids = sorted(p for p in INPUT.glob("*") if p.suffix.lower() in VIDEO_EXTS)
    if len(vids) == 1:
        return vids[0]
    if not vids:
        sys.exit(f"No video in {INPUT}. Put your episode there or pass --video.")
    sys.exit("Several videos in input/; pass --video:\n  " + "\n  ".join(v.name for v in vids))


def run_ffmpeg(args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *args], capture_output=True, text=True)


def cut_audio(video: Path, start: float, dur: float, dest: Path, track: int | None = None, lang: str | None = None) -> None:
    r = run_ffmpeg(["-ss", f"{start:.3f}", "-i", str(video), "-t", f"{dur:.3f}",
                    "-map", f"0:{mux.original_audio(mux.probe(video), track, lang)}", "-vn", "-ac", "2", "-ar", "44100",
                    "-c:a", "flac", "-sample_fmt", "s16", "-compression_level", "8", str(dest)])
    if r.returncode:
        sys.exit(f"ffmpeg audio cut failed:\n{r.stderr}")


ENGLISH_ONLY = "ALREADY_ENGLISH:"


def audio16k(video: Path, start: float, dur: float, track: int) -> "np.ndarray":
    import numpy as np  # noqa: PLC0415

    r = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{start:.3f}", "-i", str(video), "-t", f"{dur:.3f}",
                        "-map", f"0:{track}", "-ac", "1", "-ar", "16000", "-f", "f32le", "-"], capture_output=True)
    return np.frombuffer(r.stdout, np.float32).copy()


def english_subtitles(video: Path, start: float, dur: float, cdir: Path, series: str, audio_track: int | None,
                      subtitles_only: bool, language: str | None = None, force: bool = False) -> tuple[Path, dict]:
    """M6b: where the English script comes from (source.probe's plan). Returns the subtitle file (absolute
    episode times) and the job's `source_info` {mode, language, audio_track, note}."""
    from . import source  # noqa: PLC0415

    known = sorted(glossary.load_series(series).get("names") or {})  # the series' spellings for the translation
    print("Looking at the video's tracks (audio language, subtitles)...")
    p = source.probe(video)
    pl = source.plan(p["audio"], p["subtitles"], audio_track, language, force) \
        if audio_track is not None or language or force else p["plan"]
    for a in p["audio"]:
        print(f"  audio #{a['index']}: {source.lang_name(a['language'])} (tag {a['tag'] or '-'}, "
              f"detected {a['detected'] or '-'}){' default' if a['default'] else ''}")
    for t in p["subtitles"]:
        print(f"  subtitles #{t['index'] if t['index'] is not None else 'file'}: {source.lang_name(t['language'])}, "
              f"{t['kind']} ({t['codec']}) {t['title'] or ''}")
    print(f"  -> {pl['summary']}")
    if pl["mode"] is None:
        sys.exit(pl["reason"])
    track = audio_track if audio_track is not None else pl["audio_track"]
    lang = pl["language"]
    mode = pl["mode"]
    if mode == "english":
        if not subtitles_only:
            sys.exit(f"{ENGLISH_ONLY} {pl['reason'] or 'This audio track is already English.'}")
        if not pl["can_subtitle"] and mode != "transcribe":
            sys.exit(f"{ENGLISH_ONLY} This video is already in English and has English subtitles.")
        mode = "transcribe"
    if subtitles_only and mode == "subtitles":
        sys.exit("ALREADY_SUBTITLED: This video already has English subtitles, so there is nothing to add.")
    info = {"mode": {"subtitles": "subtitles", "translate": "translated", "transcribe": "transcribed"}[mode],
            "language": lang, "audio_track": track, "note": source.TRANSCRIBE_NOTE if mode == "transcribe" else None,
            "summary": pl["summary"]}
    cache = WORK / "cache" / "source"
    if mode in ("subtitles", "translate"):
        if pl.get("subs_file"):
            sub = Path(pl["subs_file"])
        else:
            t = next(t for t in subtitles.list_sub_tracks(video) if t.index == pl["sub_track"])
            sub = subtitles.extract_track(video, t, WORK)
        if mode == "subtitles":
            return sub, info
        sub_lang = next((t["language"] for t in p["subtitles"] if t["index"] == pl["sub_track"]
                         and (t.get("file") or None) == pl.get("subs_file")), lang)
        print(f"Translating the {source.lang_name(sub_lang)} subtitles to English (timing kept)...")
        return source.translate_subs(sub, sub_lang, start, dur, cdir / "english_ai.ass", cache, known), info
    # no usable text subtitles: transcribe on this Mac
    print(f"No text subtitles: transcribing the {source.lang_name(lang)} speech on this computer ({stt.label()})...")
    x = audio16k(video, start, dur, track)
    vocals = cdir / "results" / "vocals.flac"
    old = json.loads((cdir / "job_meta.json").read_text()) if (cdir / "job_meta.json").exists() else {}
    if vocals.exists() and abs(float(old.get("start", -1)) - start) < 0.01:
        print("  using the separated voice from this job's earlier GPU run")
        y = vad.load16k(vocals)
        x = y[:len(x)] if len(y) >= len(x) * 0.95 else x
    segs = source.segments_of(cache, x, lang)
    names = source.library_names(series, x, segs) if not subtitles_only else {}
    if names:
        print(f"  {len(names)} segment(s) named from the series' voice library")
    print(f"  NOTE: {source.TRANSCRIBE_NOTE}")
    return source.transcribe(x, lang, start, cdir / "english_ai.ass", cache, names, known), info


def subtitles_only(video: Path, sub_path: Path, start: float, dur: float, full: bool, cid: str, info: dict,
                   cdir: Path) -> None:
    """M6b: only an English subtitle track, no dub, no GPU: output/<cid>_subtitled.mkv with every original track."""
    import pysubs2  # noqa: PLC0415

    src = mux.probe(video)
    seek = 0.0 if full else mux.keyframe_before(video, start, mux.origin(src))
    lead = start - seek
    length = lead + dur
    subs = pysubs2.load(str(sub_path))
    out = pysubs2.SSAFile()
    for e in subs.events:
        if not e.is_comment and e.end > seek * 1000 and e.start < (seek + length) * 1000 and e.plaintext.strip():
            out.append(pysubs2.SSAEvent(start=max(0, int(e.start - seek * 1000)), end=int(e.end - seek * 1000),
                                        text=e.plaintext.replace("\n", " ").strip()))
    if not out.events:
        sys.exit("No subtitle lines in this window.")
    srt, chap = cdir / "english_ai.srt", cdir / "chapters.txt"
    out.save(str(srt))
    mux.chapters(chap, src, seek, length, None)
    dest = OUTPUT / f"{cid.removesuffix('_subs')}_subtitled.mkv"
    OUTPUT.mkdir(exist_ok=True)
    mux.mux(video, src, seek, length, full, None, srt, chap, [], dest, title=mux.AI_SUBS, audio_default=info["audio_track"])
    meta = {"clip_id": cid, "video": video.name, "stem": video.stem, "start": start, "duration": dur, "full": full,
            "source": str(video), "subs": str(sub_path), "sub_track": None, "subtitles_only": True, "source_info": info}
    (cdir / "job_meta.json").write_text(json.dumps(meta, indent=2))
    print(f"{len(out.events)} English subtitle line(s)")
    print(f"Wrote {dest.relative_to(DATA_ROOT)}  (subtitles only: every original track kept)")
    print(mux.track_table(dest))


def estimate_targets(lines: list[dict], audio: Path, dur: float) -> None:
    """Approximate Japanese voiced span per line: Silero VAD on the MIXED clip audio
    (music included, so approximate). The worker re-measures on separated vocals."""
    pr = vad.probs(vad.load16k(audio))
    wins = vad.line_windows(lines, dur)
    for ln in lines:
        sp = vad.span(pr, *wins[ln["id"]])
        if sp and sp[1] - sp[0] >= MIN_TARGET:
            ln["jp_start"], ln["jp_end"] = sp
            ln["target"] = round(sp[1] - sp[0], 3)
        else:
            ln["target"] = ln["duration"]  # no clear voice found: fall back to the subtitle slot


def restore_lost_voices(lines: list[dict]) -> None:
    """Under crowd noise or music the VAD on the mixed audio can lose most of a voice, and
    Gemini then squeezes the line into a fraction of its time. Such lines get the subtitle
    wording and slot back (the worker re-measures on the separated vocals anyway)."""
    for l in lines:
        if not l["skip"] and l["duration"] > 1.2 and l["target"] < 0.5 * l["duration"]:
            l["target"] = round(0.9 * l["duration"], 3)
            l.pop("jp_start", None)
            l.pop("jp_end", None)
            text = re.sub(r"-(kun|san|chan|senpai|sama)\b", "", l["sub_text"])
            if text != l["dub_text"]:
                print(f"  #{l['id']}: voice lost in noise; using the subtitle {text!r} instead of {l['dub_text']!r}")
                l["dub_text"] = text


def media_duration(video: Path) -> float:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(video)],
                       capture_output=True, text=True)
    return float(r.stdout.strip() or 0)


def use_clip_overrides(lines: list[dict], stem: str, cid: str) -> None:
    """Carry the manual fixes of earlier clips over to the same lines of the episode
    (same subtitle text, same episode time)."""
    clips = WORK / "clips"
    # never glob a user's file name: "[Trix] ..." would be read as a character class
    for d in sorted(p for p in (clips.iterdir() if clips.exists() else []) if p.name.startswith(f"{stem}_")):
        src, ov = d / "job" / "lines.json", d / "overrides.json"
        if d.name == cid or not src.exists() or not ov.exists():
            continue
        clip = json.loads(src.read_text())
        cl = [dict(l) for l in clip["lines"]]
        for l in cl:
            for k in ("override", "text_override", "speaker_like"):
                l.pop(k, None)
        with contextlib.redirect_stdout(io.StringIO()):
            apply_overrides(cl, ov)

        def same(c: dict) -> dict | None:
            return next((l for l in lines if l["sub_text"] == c["sub_text"]
                         and abs(l["start"] - (c["start"] + clip["start"])) < 0.6), None)

        n = 0
        by_id = {c["id"]: c for c in cl}
        for c in cl:
            t = same(c) if c.get("override") else None
            if t is None:
                continue
            for k in ("dub_text", "emotion_hint", "skip", "override", "text_override"):
                if k in c and (k not in ("dub_text", "skip") or c.get("text_override") or c["skip"]):
                    t[k] = c[k]
            if "speaker_like" in c and (o := same(by_id[c["speaker_like"]])):
                t["speaker_like"] = o["id"]
            n += 1
        print(f"Applied {n} override(s) from clip {d.name}")


def load_sep_choice() -> str | None:
    """Separation variant that won the last Colab benchmark (saved by assemble)."""
    p = DATA_ROOT / "settings" / "separation.json"
    return json.loads(p.read_text()).get("choice") if p.exists() else None


def report_regeneration(lines: list[dict], prev: dict, cdir: Path) -> None:
    """Which lines get a new text for the voice model compared with the last results (only
    these, plus lines that move or change voice, are generated again on Colab)."""
    old = {l["id"]: l for l in prev.get("lines", [])}
    out = []
    for ln in lines:
        o = old.get(ln["id"])
        if ln.get("skip") or not o or o.get("skip"):
            continue
        a, b = o.get("tts_text") or o.get("dub_text"), ln.get("tts_text") or ln["dub_text"]
        if a != b:
            out.append(f"#{ln['id']}: {a!r} -> {b!r}")
            ln["regenerate"] = "new TTS text"
        elif o.get("character") and ln.get("character") and o["character"] != ln["character"]:
            out.append(f"#{ln['id']}: voice {o['character']} -> {ln['character']}  {b!r}")
            ln["regenerate"] = "new character voice"
    (cdir / "regenerate.txt").write_text("\n".join(out) + ("\n" if out else ""))
    print(f"Lines whose TTS text or character voice changes (they are generated again): {len(out)}  -> {(cdir / 'regenerate.txt').name}")
    for x in out[:40]:
        print("  " + x)


def print_script(lines: list[dict]) -> None:
    def ts(x: float) -> str:
        return f"{int(x // 60):02d}:{x % 60:05.2f}"

    print(f"\n{'id':>3}  {'subtitle slot':<17} {'JP voice':<17} {'target':>6}  {'words':>9}  dub line   [emotion]")
    print("-" * 110)
    for ln in lines:
        jp = f"{ts(ln['jp_start'])}-{ts(ln['jp_end'])}" if "jp_start" in ln else "(no VAD: slot)"
        slot = f"{ts(ln['start'])}-{ts(ln['end'])}"
        if ln.get("skip"):
            print(f"{ln['id']:>3}  {slot:<17} {jp:<17} {ln['target']:>5.2f}s  {'':>9}  (SKIP: keep original) {ln['sub_text']}")
            continue
        lo, hi = word_budget(ln)
        n = word_count(ln["dub_text"])
        prob = budget_problem(ln, ln["dub_text"])
        flag = f"  <- {prob}" if prob else ""
        src = " (override)" if ln.get("override") else " (Colab rewrite)" if ln.get("rewritten_from") else ""
        who = f"{ln.get('character', '?')}" + (f" = #{ln['speaker_like']}" if ln.get("speaker_like") else "")
        print(f"{ln['id']:>3}  {slot:<17} {jp:<17} {ln['target']:>5.2f}s  {n:>2} ({lo}-{hi})  "
              f"<{who}> {ln['dub_text']}   [{ln['emotion_hint']}]{src}{flag}")
        if ln.get("tts_text"):
            print(f"{'':>58}TTS: {ln['tts_text']}")
    print()


def main() -> None:
    ap = argparse.ArgumentParser(prog="prepare", description="Prepare a dub job for the Colab worker.")
    ap.add_argument("--full", action="store_true", help="the whole file (instead of --start/--duration)")
    ap.add_argument("--start", help="clip start, e.g. 00:04:03")
    ap.add_argument("--duration", type=float, help="clip length in seconds")
    ap.add_argument("--keep-original", action="append", default=[], metavar="MM:SS-MM:SS",
                    help="episode time range to leave undubbed; repeatable. Replaces a detected OP/ED it overlaps, "
                         "otherwise adds one. 'none' clears the detected ranges")
    ap.add_argument("--keep-script", action="store_true",
                    help="applying fixes: every line keeps its script from the last prepare; only lines without one "
                         "are written by the language model (no other line's text or voice changes)")
    ap.add_argument("--redo-weak", action="store_true",
                    help="ask again for cached Gemini answers that only the weak fallback model (flash-lite) gave")
    ap.add_argument("--use-clip-overrides", action=argparse.BooleanOptionalAction, default=None,
                    help="with --full: also apply the overrides of this video's earlier clips to their lines. "
                         "Remembered for later rebuilds until you pass --no-use-clip-overrides")
    ap.add_argument("--video", help="video path (default: the only video in input/)")
    ap.add_argument("--sub-track", type=int, help="ffprobe stream index of the subtitle track")
    ap.add_argument("--subs", help="external subtitle file (overrides auto-discovery)")
    ap.add_argument("--series", help="the series this video belongs to (default: recognised from the file name)")
    ap.add_argument("--audio-track", type=int, help="ffprobe stream index of the audio to dub (default: detected)")
    ap.add_argument("--source-language", help="the spoken language the user chose (two letters; wins over detection)")
    ap.add_argument("--dub-anyway", action="store_true", help="dub even when the speech sounds English")
    ap.add_argument("--subtitles-only", action="store_true",
                    help="only make an English subtitle track (no dub, no GPU): output/<clip>_subtitled.mkv")
    args = ap.parse_args()

    require_ffmpeg()
    video = find_video(args.video)
    if args.series:
        print(f"Series: {glossary.use_series(video.stem, args.series)}")
    if args.full:
        start, dur = 0.0, media_duration(video)
        cid = f"{video.stem}_full"
    elif args.start and args.duration:
        start, dur = parse_time(args.start), args.duration
        cid = clip_id(video.stem, start)
    else:
        sys.exit("Pass --full, or --start and --duration.")
    if args.subtitles_only:
        cid += "_subs"  # its own clip folder: never touches a dub of the same video
    try:
        for r in args.keep_original:
            if r != "none":
                songs.parse_range(r)
    except ValueError as e:
        sys.exit(str(e))
    cdir = clip_dir(cid)
    job = cdir / "job"
    old_meta = json.loads((cdir / "job_meta.json").read_text()) if (cdir / "job_meta.json").exists() else {}
    if args.use_clip_overrides is None:
        args.use_clip_overrides = bool(old_meta.get("use_clip_overrides"))
    print(f"Video:  {video.name}\nWindow: {songs.mmss(start)} + {dur:g}s  ->  clip {cid}")

    if job.exists():
        shutil.rmtree(job)
    job.mkdir(parents=True)
    OUTPUT.mkdir(exist_ok=True)

    # --- subtitles (extracted once per video into work/); M6b: translated or transcribed when there are no English ones
    source_info = {"mode": "subtitles", "language": None, "audio_track": args.audio_track, "note": None}
    if args.subs:
        sub_path = Path(args.subs).resolve()
    elif args.sub_track is not None:
        tracks = {t.index: t for t in subtitles.list_sub_tracks(video)}
        if args.sub_track not in tracks:
            sys.exit(f"No subtitle stream with index {args.sub_track}. Available: {sorted(tracks)}")
        sub_path = subtitles.extract_track(video, tracks[args.sub_track], WORK)
    else:
        sub_path, source_info = english_subtitles(video, start, dur, cdir, glossary.load(video.stem)["series"],
                                                  args.audio_track, args.subtitles_only, args.source_language,
                                                  args.dub_anyway)
    if args.subtitles_only:
        subtitles_only(video, sub_path, start, dur, args.full, cid, source_info, cdir)
        return
    external = sub_path.parent != WORK
    print(f"Subtitle file: {sub_path.name}")

    lines, display = subtitles.load_clean_lines(sub_path, start, dur)
    if not lines:
        sys.exit("No dialogue lines in this window.")
    # --- opening / ending: keep the original audio there
    ep = [{"start": l["start"] + start, "end": l["end"] + start, "sub_text": l["sub_text"]} for l in lines]
    found = songs.detect(video, ep)
    keep_abs = songs.apply_manual(found, args.keep_original)
    keep = [{**r, "start": round(max(0.0, r["start"] - start), 3), "end": round(min(dur, r["end"] - start), 3)}
            for r in keep_abs if r["end"] > start and r["start"] < start + dur]
    print("\nKept in the original Japanese (not dubbed):" + ("" if keep else " nothing"))
    for r in keep:
        print(f"  {r['kind']:<6} {songs.mmss(r['start'] + start)} - {songs.mmss(r['end'] + start)}  "
              f"({r['end'] - r['start']:.0f} s)  from {r['why']}")
    n0 = len(lines)
    lines = [l for l in lines if not songs.kept(l, keep)]
    if n0 != len(lines):
        print(f"  {n0 - len(lines)} subtitle line(s) inside these ranges are left out")
    for i, l in enumerate(lines, 1):
        l["id"] = i
    eds = [r for r in keep if r["kind"] == "ED"]
    if eds:
        after = [l for l in lines if l["start"] > eds[-1]["end"] - 1]
        print(f"  after the ending: {len(after)} dialogue line(s)" + (" (dubbed)" if after else " - no next-episode preview to dub"))

    print(f"\n{len(lines)} dialogue lines to process")
    if not args.full:
        subtitles.print_table(lines)

    # --- media
    print("Cutting the audio...")
    cut_audio(video, start, dur, job / "clip_audio.flac", source_info["audio_track"], source_info["language"])
    print("Estimating Japanese voiced span per line (Silero VAD on the clip audio)...")
    estimate_targets(lines, job / "clip_audio.flac", dur)
    subtitles.write_clip_subs(display, cdir / "clip_subs.srt")  # unsplit, as originally shown

    # --- Gemini: dub script, then per-clip overrides, then series name glossary
    ctx = []
    for a, b in ((max(0.0, start - 60), min(60.0, start)), (start + dur, 20.0)):
        with contextlib.redirect_stdout(io.StringIO()):
            ctx.append([l["sub_text"] for l in subtitles.load_clean_lines(sub_path, a, b)[0]] if b > 0 else [])
    known = glossary.load(video.stem)
    style = known.get("style")  # M7e: the series' translation style
    keep = load_script(cdir) if args.keep_script else None
    n_script = pending_batches(lines, WORK / "cache", args.redo_weak, style, keep)
    n_names = int(glossary.needs_extraction(video.stem, sub_path))
    n_char = characters.pending(lines, (ctx[0], ctx[1]), known["series"], known["names"], WORK / "cache", args.redo_weak) or n_names
    lo = n_script + n_names + n_char
    print(f"\nGemini requests this run: {lo} to {lo + n_script}  = {n_script} dub-script batch(es) + up to {n_script} "
          f"word-range fix(es) + {n_char} speaker attribution + {n_names} name list  (everything else is cached)")
    print("  A model that is overloaded or out of quota costs one extra failed request before the next one is tried.")
    lines = adapt_lines(lines, WORK / "cache", args.redo_weak, style, list(known["names"]), keep)
    save_script(cdir, lines)
    restore_lost_voices(lines)
    lines = apply_rewrites(lines, cdir / "rewrites.json")
    if args.use_clip_overrides:
        use_clip_overrides(lines, video.stem, cid)
    if ch := mark_chants(lines, list(known["names"])):
        print(f"Crowd chants kept original: {', '.join(f'#{i}' for i in ch)}")
    lines = apply_overrides(lines, cdir / "overrides.json")
    g = glossary.extract_names(video.stem, sub_path)
    if choices := glossary.choose_spellings(video.stem):
        print("\nTTS spelling per name (one for the whole series):")
        for c in choices:
            print("  " + c)
        g = glossary.load(video.stem)
    previous = cdir / "results" / "report.json"
    prev = json.loads(previous.read_text()) if previous.exists() else {}
    if prev:
        print(f"Stammers: {glossary.pin_stammers(lines, prev, g)} line(s) keep the form they were spoken with last time")
    glossary.apply(lines, g)
    prev_job = job / "lines.json"
    prev_meta = json.loads(prev_job.read_text()) if args.keep_script and prev_job.exists() else {}
    if prev_meta.get("lines") and characters.pending(lines, (ctx[0], ctx[1]), g["series"], g["names"], WORK / "cache",
                                                      args.redo_weak):
        # applying fixes: the speakers as they were (a new attribution request would change other lines' voices)
        old = {x["id"]: x for x in prev_meta["lines"]}
        for l in lines:
            if (m := old.get(l["id"])) and m.get("sub_text") == l["sub_text"]:
                l["character"], l["character_confidence"] = m.get("character") or "unknown", m.get("character_confidence") or "low"
            else:
                l.setdefault("character", "unknown")
                l.setdefault("character_confidence", "low")
        model, trust = "the previous attribution (applying fixes)", bool(prev_meta.get("character_trust", True))
    else:
        model = characters.attribute(lines, (ctx[0], ctx[1]), g["series"], g["names"], WORK / "cache", args.redo_weak)
        trust = not characters.is_weak(model)
    full = clip_dir(f"{video.stem}_full") / "job" / "lines.json"
    if not trust and not args.full and full.exists() and (ep := json.loads(full.read_text())).get("character_trust"):
        for l in lines:
            m = next((x for x in ep["lines"] if x["sub_text"] == l["sub_text"]
                      and abs(x["start"] - l["start"] - start) < 0.6), None)
            l["character"], l["character_confidence"] = (m["character"], m["character_confidence"]) if m else ("unknown", "low")
        trust, model = True, "the full episode's attribution"
    if model == "subtitles":
        print("Characters: named by the subtitle file on every line")
    else:
        print(f"Characters guessed by: {model}" + (f" ({characters.from_subtitles(lines)} line(s) named by the subtitle file)"
              if characters.from_subtitles(lines) else "") + ("" if trust else "  <- WEAK MODEL: the worker will group by "
              "voice only and use these names just as labels. Re-run with --redo-weak when Gemini quota is available."))
    cast = {l["character"].lower() for l in lines}
    for l in lines:
        if c := l.get("character_override"):
            if c.lower() not in cast:
                print(f"  WARNING: #{l['id']} character {c!r} says no other line; its own clip will be the voice")
            l["character"] = next((x["character"] for x in lines if x["character"].lower() == c.lower()
                                   and not x.get("character_override")), c)
            l["character_confidence"] = "manual"
    decisions = []
    if prev and trust:
        decisions = speaker_resolve.resolve(lines, prev, cdir, WORK / "cache", g["series"], args.redo_weak)
        if decisions:
            print(f"\nSpeaker disagreements settled automatically ({len(decisions)} line(s); "
                  f"{(cdir / 'speaker_decisions.json').name}):")
            for x in speaker_resolve.summary(decisions):
                print("  " + x)
            if weak := [e["line"] for e in decisions if characters.is_weak(e.get("judge_model") or "")]:
                print("  judged by a weak model (provisional; re-run with --redo-weak when Gemini is less busy): "
                      + ", ".join(f"#{i}" for i in weak))
            for e in decisions:
                print(f"  #{e['line']:>3} {e['gemini']:<12} {e['gemini_similarity'] or 0:.2f} | {e['audio'] or '-':<12} "
                      f"{e['audio_similarity'] or 0:.2f}  {e['rule']:<6} -> {e['applied']:<12} "
                      f"{e.get('clue') or e.get('note') or ''}  \"{e['sub_text'][:50]}\"")
    speaker_check = characters.check(lines, model)
    if w := speaker_check["warning"]:
        print(f"\nWARNING: {w['message']}\n  What to do: {w['action']}")
    if prev:
        report_regeneration(lines, prev, cdir)
    used = sorted({n for l in lines for n in l.get("names", [])})
    if used:
        print("Names in this clip: " + ", ".join(
            f"{n} ({g['names'][n]['status']}" + (f", TTS '{g['names'][n]['tts']}'" if g['names'][n]['tts'] != n else "") + ")"
            for n in used))
    print("\nDub script:")
    print_script(lines)

    # --- job package
    episode = media_duration(video)
    meta = {"clip_id": cid, "video": video.name, "stem": video.stem, "start": start, "duration": dur,
            "episode_duration": episode, "full": args.full, "source": str(video), "subs": str(sub_path),
            "sub_track": None if external else int(re.search(r"track(\d+)", sub_path.name)[1]), "use_clip_overrides": args.use_clip_overrides, "keep_original": keep, "character_trust": trust, "speakers": speaker_check, "series": g["series"],
            "audio_track": source_info["audio_track"], "source_info": source_info,
            "glossary": {n: {k: e[k] for k in ("tts", "status", "votes", "retry") if k in e} for n, e in g["names"].items()},
            "stammers": g.get("stammers", {}), "sep_choice": load_sep_choice(), "speaker_decisions": decisions,
            "llm_log": llm.LOG, "llm_out": llm.out_models(),  # Gemini models out of quota: the worker skips them
            "lines": lines}
    (job / "lines.json").write_text(json.dumps(meta, ensure_ascii=False, indent=2))
    (cdir / "job_meta.json").write_text(json.dumps({k: v for k, v in meta.items() if k != "lines"}, indent=2))
    for f in ("colab_worker.py", "speaker_embed.py", "vad.py", "asr.py", "names_check.py", "tts_text.py", "gemini_rest.py", "pack_results.py", "character_bank.py", "placement.py",
              "groq_rest.py", "runtime_cache.py", "env_cache.py", "setup_runtime.sh", "remote_job.sh"):
        shutil.copy2(COLAB_DIR / f, job / f)
    from .core import voicelib  # noqa: PLC0415

    try:
        if n_ref := voicelib.ship(g["series"], job):
            print(f"Voice library ({g['series']}): {n_ref} character reference(s) go along for characters with little clean speech")
    except Exception as e:  # noqa: BLE001 - the dub works without the library
        print(f"WARNING: the series' voice library could not be added ({e}); every character uses its own lines")

    zip_path = OUTPUT / f"{cid}_job.zip"
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        for f in sorted(job.iterdir()):
            if f.is_file():
                zf.write(f, f"job/{f.name}", compress_type=zipfile.ZIP_STORED if f.suffix == ".flac" else None)
        for f in sorted((job / "library").glob("*")) if (job / "library").exists() else []:
            zf.write(f, f"job/library/{f.name}")
    size_mb = zip_path.stat().st_size / 1e6
    n_dub = sum(not l["skip"] for l in lines)
    print("\nLLM requests this run (step: provider x times): " + ("; ".join(llm.summary()) or "none, everything was cached"))
    print(f"Wrote {zip_path.relative_to(DATA_ROOT)} ({size_mb:.1f} MB): {n_dub} lines to dub, {len(lines) - n_dub} kept original.")
    if (d := drive_dir()) is not None:
        d.mkdir(parents=True, exist_ok=True)
        shutil.copy2(zip_path, d / zip_path.name)
        print(f"Copied to Google Drive: {d / zip_path.name}  (the notebook picks the newest *_job.zip)")
    if os.environ.get("DUBPOC_JOB_ID"):
        return  # run by Kodama (the app / `job`): the job goes on by itself; the manual notebook steps below don't apply
    if d is None:
        print(f"No Google Drive for desktop found: upload {zip_path.name} to 'My Drive/anime-dub/' for USE_DRIVE,")
        print("or upload it in the notebook when asked.")
    print(f"""
Next steps:
  1. Colab: Runtime -> Run all (T4 GPU). It works through every *_job.zip in My Drive/anime-dub/ without a newer results zip (or asks to upload).
  2. Put {cid}_results.zip in output/ (or leave it on Drive) and run:  uv run assemble
""")


if __name__ == "__main__":
    main()

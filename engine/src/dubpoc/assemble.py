"""Step 3 (Mac): mux the English AI dub + original Japanese + subs into an MKV."""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import wave
import zipfile
from pathlib import Path

from .paths import DATA_ROOT
from . import dubsubs, glossary, subtitles
from . import mux as muxer
from .clips import clip_dir
from .drive import drive_dir

WORK = DATA_ROOT / "work"
OUTPUT = DATA_ROOT / "output"


def find_results_zip() -> Path | None:
    """Newest <clip>_results.zip in output/, the Drive folder, or ~/Downloads (copied into output/)."""
    places = [OUTPUT]
    if (d := drive_dir()) is not None:
        places.append(d)
    places.append(Path.home() / "Downloads")
    found = [z for pl in places if pl.exists() for z in list(pl.glob("*_results.zip")) + list(pl.glob("results.zip"))]
    if not found:
        return None
    z = max(found, key=lambda z: z.stat().st_mtime)
    if z.parent != OUTPUT:
        dest = OUTPUT / z.name
        shutil.copy2(z, dest)
        print(f"Copied {z} -> {dest.relative_to(DATA_ROOT)}")
        z = dest
    return z


LENGTH_SLACK_S = 5.0  # a track this much shorter / longer than the clip is padded / cut, not an error


def mmss(t: float) -> str:
    return f"{int(t // 60)}:{int(t % 60):02d}"


def build_track(res_dir: Path, report: dict, original: Path) -> Path:
    """Join the finished chunks sample-exactly; after the last one, the original audio."""
    out = res_dir / "english_mix.wav"

    def pcm(*args: str):
        return subprocess.Popen(["ffmpeg", "-v", "error", *args, "-f", "s16le", "-ac", "2", "-ar", "44100", "-"],
                                stdout=subprocess.PIPE)

    total = round(report["duration"] * 44100)
    with wave.open(str(out), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(44100)
        jobs = [["-i", str(res_dir / "chunks" / c["mix"])] for c in sorted(report["chunks"], key=lambda c: c["index"])]
        for k, args in enumerate([*jobs, None]):
            if args is None:
                if not report.get("partial"):
                    break
                args = ["-i", str(original), "-af", f"atrim=start_sample={w.getnframes()},asetpts=PTS-STARTPTS"]
            p = pcm(*args)
            while block := p.stdout.read(1 << 20):
                w.writeframes(block)
            if p.wait():
                sys.exit(f"Could not decode audio: {args[1]}")
        n = w.getnframes()
        if 0 < total - n <= 44100 * LENGTH_SLACK_S:  # short: the original audio (background, music), then silence
            p = pcm("-i", str(original), "-af", f"atrim=start_sample={n}:end_sample={total},asetpts=PTS-STARTPTS")
            while (block := p.stdout.read(1 << 20)) and w.getnframes() < total:
                w.writeframes(block[:(total - w.getnframes()) * 4])
            p.wait()
            if (rest := total - w.getnframes()) > 0:
                w.writeframes(b"\0" * rest * 4)
            print(f"The joined English track was {(total - n) / 44100:.2f}s shorter than the clip "
                  f"({n / 44100:.2f}s vs {total / 44100:.2f}s): the end is filled with the original audio.")
    if abs(n - total) > 44100 * LENGTH_SLACK_S:
        sys.exit(f"The joined English track is {n / 44100:.2f}s but the clip is {total / 44100:.2f}s: more than "
                 f"{LENGTH_SLACK_S:.0f}s apart, so a chunk is probably missing. Run the GPU step again for this video.")
    if n > total:  # longer: cut the end
        with wave.open(str(out), "rb") as r:
            params, frames = r.getparams(), r.readframes(total)
        with wave.open(str(out), "wb") as w:
            w.setparams(params)
            w.writeframes(frames)
        print(f"The joined English track was {(n - total) / 44100:.2f}s longer than the clip: the end is cut.")
    return out


def add_lead_in(mix: Path, source: Path, audio: int, seek: float, lead: float) -> Path:
    """A clip's copied video starts on the keyframe before it: the dub track plays the
    original audio until the clip itself begins."""
    n = round(lead * 44100)
    if n <= 0:
        return mix
    p = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{seek:.4f}", "-i", str(source), "-map", f"0:{audio}", "-t",
                        f"{lead + 0.1:.3f}", "-f", "s16le", "-ac", "2", "-ar", "44100", "-"], capture_output=True)
    pre = p.stdout[: n * 4].ljust(n * 4, b"\0")
    out = mix.with_name("english_track.wav")
    with wave.open(str(mix), "rb") as r, wave.open(str(out), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(44100)
        w.writeframes(pre)
        while block := r.readframes(1 << 18):
            w.writeframes(block)
    return out


def shift_srt(src: Path, by: float, dest: Path) -> Path:
    import pysubs2  # noqa: PLC0415

    subs = pysubs2.load(str(src))
    subs.shift(s=by)
    subs.save(str(dest))
    return dest


def find_subs(meta: dict, source: Path, cdir: Path) -> Path:
    """The original English subtitles the dub was made from."""
    if (p := meta.get("subs")) and Path(p).exists() and not meta.get("sub_track"):
        return Path(p)
    if not meta.get("sub_track") and (ext := subtitles.find_external_subs(source)):
        return ext
    tracks = subtitles.list_sub_tracks(source)
    t = next((t for t in tracks if t.index == meta.get("sub_track")), None) or subtitles.pick_sub_track(tracks)
    return subtitles.extract_track(source, t, cdir)


def main() -> None:
    ap = argparse.ArgumentParser(prog="assemble", description="Build the dubbed MKV from Colab results.")
    ap.add_argument("--results", default=None, help="results.zip from Colab (default: output/, then Google Drive)")
    ap.add_argument("--no-eval-data", action="store_true",
                    help="don't embed report.json + original vocals in the MKV (needed by `uv run evaluate`)")
    args = ap.parse_args()

    if args.results:
        results_zip = Path(args.results).expanduser().resolve()
    else:
        results_zip = find_results_zip()
    if results_zip is None or not results_zip.exists():
        sys.exit("No *_results.zip found in output/, Google Drive (anime-dub/) or ~/Downloads. Pass --results.")
    print(f"Results: {results_zip}")

    with zipfile.ZipFile(results_zip) as zf:
        report = json.loads(zf.read("results/report.json")) if "results/report.json" in zf.namelist() else {"lines": []}
    cid = report.get("clip_id") or results_zip.name.removesuffix("_results.zip")
    cdir = clip_dir(cid)
    meta_p = cdir / "job_meta.json"
    if not meta_p.exists():
        sys.exit(f"Missing {meta_p.relative_to(DATA_ROOT)} — run `uv run prepare` for clip {cid} first.")
    meta = json.loads(meta_p.read_text())
    source = Path(meta.get("source") or DATA_ROOT / "input" / meta["video"])
    if not source.exists():
        sys.exit(f"The source video is missing: {source}")

    res_dir = cdir / "results"
    shutil.rmtree(res_dir, ignore_errors=True)
    with zipfile.ZipFile(results_zip) as zf:
        zf.extractall(cdir)  # zip contains results/...
    partial, dub_end = bool(report.get("partial")), report.get("dub_end", 0.0)
    if report.get("chunks"):
        mix = build_track(res_dir, report, cdir / "job" / "clip_audio.flac")
    else:
        mix = res_dir / "english_mix.wav"  # results from before chunked processing
    if not mix.exists():
        sys.exit("The results zip contains no English audio — has the worker finished a chunk yet?")
    if report.get("start") is not None and abs(report["start"] - meta["start"]) > 0.01:
        sys.exit(f"results are for start={report['start']}s but clip {cid} starts at {meta['start']}s.")

    out = OUTPUT / f"{cid}_dubbed{'_partial' if partial else ''}.mkv"
    if partial:
        print(f"PARTIAL: dubbed up to {mmss(dub_end)} ({len(report['chunks'])} of {report['chunks_total']} chunks); "
              "original Japanese after that")
    info = muxer.probe(source)
    start, full = float(meta["start"]), bool(meta.get("full"))
    seek = 0.0 if full else muxer.keyframe_before(source, start, muxer.origin(info))
    lead = start - seek
    length = lead + float(meta["duration"])
    src_info = meta.get("source_info") or {}
    track = add_lead_in(mix, source, muxer.original_audio(info, meta.get("audio_track"), src_info.get("language")), seek, lead)
    report.setdefault("start", start)
    report.setdefault("duration", meta["duration"])
    srt, chap = res_dir / "ai_dub.srt", res_dir / "chapters.txt"
    counts = dubsubs.build(report, find_subs(meta, source, cdir), srt, lead)
    muxer.chapters(chap, info, seek, length, lead + dub_end if partial else None)
    # Evaluation data travels inside the MKV, so the file can be renamed freely.
    attachments = []
    if not args.no_eval_data:
        (res_dir / "report_mkv.json").write_text(json.dumps({**report, "mkv_lead_in": round(lead, 6),
                                                             "source_language": src_info.get("language")}, ensure_ascii=False))
        attachments.append((res_dir / "report_mkv.json", "report.json", "application/json"))
        if (res_dir / "vocals.flac").exists():
            attachments.append((res_dir / "vocals.flac", "vocals.flac", "audio/flac"))
    staged = out.with_name(out.stem + ".new.mkv")
    # M6b: English made by the app (translated or transcribed) also goes in as its own "English (AI)" track
    ai = cdir / "clip_subs.srt" if src_info.get("mode") in ("translated", "transcribed") else None
    if ai is not None and lead > 0.001:
        ai = shift_srt(ai, lead, res_dir / "english_ai.srt")
    muxer.mux(source, info, seek, length, full, track, srt, chap, attachments, staged,
              ai_subs=ai if ai is not None and ai.exists() else None)
    if out.exists() and not partial:  # keep earlier versions for `uv run evaluate`
        n = 1
        while (old := OUTPUT / f"{cid}_dubbed_v{n}.mkv").exists():
            n += 1
        out.rename(old)
        print(f"Kept the previous version as {old.relative_to(DATA_ROOT)}")
    staged.replace(out)
    print(f"Wrote {out.relative_to(DATA_ROOT)}  (AI dub subtitles: {counts['dubbed']} spoken + {counts['original']} original)")
    print(dubsubs.summary(counts, report, srt))
    if lead > 0.001:
        print(f"  starts {lead:.2f}s before the clip, on the keyframe at {seek:.3f}s (the video is copied, not re-encoded)")
    print(muxer.track_table(out))
    if not args.no_eval_data and not (res_dir / "vocals.flac").exists():
        print("  note: this results.zip has no vocals.flac (older worker) — evaluate will fall back to the mixed audio.")

    # --- quality report
    if devices := report.get("devices"):
        print("\nDevices: " + "; ".join(f"{k}: {v}" for k, v in devices.items()))
    if timings := report.get("timings_s"):
        print("Colab timings: " + ", ".join(f"{k} {v:.0f}s" for k, v in timings.items()))
    if est := report.get("full_episode_estimate_s"):
        print(f"Full-episode estimate ({est['episode_seconds'] / 60:.0f} min): ~{est['total_minutes']} min on Colab"
              + (f"  ({est['note']})" if "note" in est else ""))
    for x in report.get("sessions") or []:
        print(f"  Colab session: {x['gpu']} {x['precision'] or ''}, {x['minutes']} min")
    lines = [l for l in report.get("lines", []) if not l.get("pending")]
    skipped = [l for l in lines if l.get("skip")]
    stretched = [l for l in lines if not l.get("skip") and l.get("stretch", 1) >= 1.08]
    short_ref = [l for l in lines if not l.get("skip") and l.get("ref_len", 99) < 1.5]
    warned = [l for l in lines if l.get("warnings")]
    print(f"\nQuality report: {len(lines)} lines, {len(lines) - len(skipped)} dubbed, {len(skipped)} kept original")

    def show(title: str, items: list[dict], fmt) -> None:
        print(f"\n{title}: {len(items)}")
        for l in items:
            print(f"  #{l['id']:<3} {fmt(l)}")

    show("Sped up near the 1.10x cap (>=1.08x)", stretched, lambda l: f"{l['stretch']}x  gen {l.get('gen_len')}s -> slot {l.get('target_len')}s  \"{l['dub_text']}\"")
    show("Short references (<1.5s, weaker voice match)", short_ref, lambda l: f"ref {l['ref_len']}s  \"{l['dub_text']}\"")
    show("Skipped (original audio kept)", skipped, lambda l: l["sub_text"])
    show("Lines with warnings", warned, lambda l: "; ".join(l["warnings"]))
    show("Dual-speaker splits", [l for l in lines if l.get("split_method")],
         lambda l: f"{l['split_method']}  {l['start']:.2f}-{l['end']:.2f}  \"{l['sub_text']}\"")
    if spk := report.get("speakers"):
        print(f"\nSpeakers (voice bank): {len(spk)} — check the grouping:")
        for sp in spk:
            b = sp.get("bank")
            if sp.get("type"):
                b = sp.get("bank")
                print(f"  {sp['name']:<20} {sp['line_count']:>3} lines {sp['seconds']:6.1f}s  English consistency {sp.get('consistency')} "
                      f"(Japanese {sp.get('jp_consistency')})  flagged {len(sp.get('flagged') or [])}")
                for x in (b or {}).get("source") or ([f"lines {b['lines']}"] if b else [sp.get("note")]):
                    print(f"        voice from: {x}")
                continue
            if "samples" in sp:
                print(f"  {sp['speaker']} {sp['name']}: {sp['line_count']} lines, {sp['seconds']:.0f}s of voice")
                for x in sp["samples"]:
                    print(f"      {x}")
            print(f"    {sp['speaker']}: lines {sp['lines']}"
                  + (f"  | bank {b['seconds']}s from lines {b['lines']}" if b else "  | own clips (too little audio)")
                  + (f"  | merged in {[m['lines'] for m in sp['merged']]}" if sp.get("merged") else ""))
    if cuts := report.get("cut_lines"):
        print(f"\nLines that overlap the next one, or where the voice model stopped mid-word (confirmed by Whisper): {len(cuts)}")
        for c in cuts:
            print(f"  #{c['id']:<3} {c['what']}  \"{c['dub_text']}\"")
    changes = glossary.merge_updates(meta["stem"], report.get("glossary_updates") or {})
    if changes:
        print(f"\nName glossary updated ({glossary.path_for(meta['stem']).relative_to(DATA_ROOT)}):")
        for c in changes:
            print(f"  {c}")
    glossary.merge_stammers(meta["stem"], report.get("stammer_forms") or {})
    for st in report.get("stammers") or []:
        if not st["ok"] or len(st["tried"]) > 1:
            print(f"  stammer #{st['id']}: {'ok' if st['ok'] else 'STILL MISHEARD'} {st['tried']}")
    if rws := [r for r in report.get("rewrites") or [] if r.get("kept")]:
        rp = cdir / "rewrites.json"
        old = {(r["id"], r["sub_text"]): r for r in (json.loads(rp.read_text()) if rp.exists() else [])}
        for r in rws:
            old[(r["id"], r["sub_text"])] = {k: r[k] for k in ("id", "sub_text", "from", "to")}
        rp.write_text(json.dumps(list(old.values()), ensure_ascii=False, indent=2) + "\n")
        print(f"\nRewritten in Colab ({len(rws)}), reused by the next prepare:")
        for r in rws:
            print(f"  #{r['id']:<3} \"{r['from']}\" -> \"{r['to']}\"  ({r['got_before']}s -> {r['got_after']}s, target {r['target_s']}s)")
    if dis := report.get("speaker_disagreements"):
        print(f"\nLines that may have the wrong speaker (nothing was moved; fix with \"character\" in overrides.json): {len(dis)}")
        for x in dis:
            if "sounds_like" in x:
                print(f"  #{x['line']:<4} {x['character']} ({x['similarity']}) sounds like {x['sounds_like']} "
                      f"({x['sounds_like_similarity']}): {x['text']}")
                continue
            print("  " + json.dumps(x, ensure_ascii=False))
    if sb := report.get("separation_benchmark"):
        print("\nSeparation benchmark (bleed compared with roformer_fp32):")
        for r in sb["results"]:
            print(f"  {r['variant']:<24}" + (f" {r['seconds']}s ({r['s_per_s']} s/s)  speech left in background "
                  f"{r['speech_in_bg']:.1%}, voice gain {r['voice_in_bg_db']} dB, music in vocals {r['music_in_vocals_db']} dB"
                  f"  {'similar' if r['similar'] else 'WORSE'}" if "seconds" in r else f" failed: {r['error']}"))
        print(f"  -> using {sb['choice']}")
        sp = DATA_ROOT / "settings" / "separation.json"
        sp.parent.mkdir(exist_ok=True)
        sp.write_text(json.dumps({"choice": sb["choice"], "clip": cid, "results": sb["results"]}, indent=2) + "\n")
    if tb := report.get("tts_benchmark"):
        print("\nTTS options on the GPU (not adopted automatically; listen to results/tts_bench/):")
        for r in tb:
            print(f"  {r['option']:<22} {r['seconds']}s for {r['audio_s']}s audio ({r['rtf']} s/s)  "
                  f"words heard right {r['word_accuracy']}, voice similarity {r['voice_sim']}")
    if sp := report.get("speed"):
        print("\nSpeed (seconds of processing per second of playback):")
        for k, v in sp.items():
            print(f"  {k:<24} {v['seconds']:>7}s  {v['per_audio_second']}")
    if dl := report.get("downloads_s"):
        print("Weight downloads (one-time, separate): " + ", ".join(f"{k} {v}s" for k, v in dl.items()))
    if rw := report.get("needs_rewrite"):
        print(f"\nNeeds rewrite (still >15% off the Japanese speech after stretching): {len(rw)}")
        for r in rw:
            print(f"  #{r['id']:<3} {r['problem']}: {r['got_s']}s vs {r['target_s']}s -> aim for {r['suggest']}  \"{r['dub_text']}\"")
        print(f"  Fix them in {(cdir / 'overrides.json').relative_to(DATA_ROOT)} and re-run prepare + Colab.")
    print(f"\nOpen it:  open -a IINA {out.relative_to(DATA_ROOT)}   (or VLC; switch audio track to compare)")


if __name__ == "__main__":
    main()

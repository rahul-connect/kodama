"""Videos of any length on a remote GPU (docs/PRODUCT_SPEC.md §5, "Long videos").

A job's GPU work is sent as one or more *parts*. Each part is its own small job package named only by the job id and
the part number (`j_ab12cd_p03_job.zip`; the video's name never goes to Colab, Kaggle or Drive): the lines of a time
range, the audio of that range and the times shifted to start at 0. The runner sends the parts in order (one remote
run each; a set-up Colab session is handed from part to part), keeps each part's results, and `merge` joins the
finished parts back into one ordinary results zip for `assemble` (partial when not all are done).

- `plan`: where to split (between lines, in the longest pause near each target), stored in `<remote dir>/parts.json`
  so it never changes for a job (a re-dub must find the same parts).
- A part is finished when its results zip is kept with the *content key* of its package (the lines, glossary, voice
  settings and audio range it was made from): a re-dub runs again only the parts whose content changed.
- Short videos are one part (the whole package, renamed): nothing changes for them.
"""

from __future__ import annotations

import hashlib
import json
import math
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

PART_MAX_S = 25 * 60  # a part is at most ~25 min of video …
PART_BYTES = 60_000_000  # … and its package about 50–60 MB (lossless audio is ~4.5 MB per minute)
PART_MIN_S = 10 * 60  # never split into parts shorter than this
TIME_KEYS = ("start", "end", "jp_start", "jp_end", "place", "place_end")
KEY_FIELDS = ("glossary", "stammers", "sep_choice", "series", "audio_track", "use_clip_overrides", "character_trust")
SR = 44100


def mmss(t: float) -> str:
    t = int(t)
    return f"{t // 3600}:{t % 3600 // 60:02d}:{t % 60:02d}" if t >= 3600 else f"{t // 60}:{t % 60:02d}"


def remote_id(job_id: str, k: int, n: int) -> str:
    """The only name a remote GPU sees: the job id (+ the part number when there are several)."""
    return job_id if n == 1 else f"{job_id}_p{k + 1:02d}"


def count_for(duration: float, audio_bytes: int) -> int:
    n = max(math.ceil(duration / PART_MAX_S), math.ceil(audio_bytes / PART_BYTES))
    return max(1, min(n, int(duration // PART_MIN_S) or 1))


def split_points(lines: list[dict], duration: float, n: int) -> list[float]:
    """n-1 cut times near i*duration/n (±90 s), in the middle of a pause between lines."""
    spans = sorted((float(l["start"]), float(l["end"])) for l in lines)
    gaps, last = [], 0.0
    for a, b in spans:
        if a > last:
            gaps.append((last, a))
        last = max(last, b)
    gaps.append((last, duration))
    cuts = []
    for i in range(1, n):
        target = duration * i / n
        near = [(g1 - g0, (g0 + g1) / 2) for g0, g1 in gaps
                if abs((g0 + g1) / 2 - target) <= 90 and (g0 + g1) / 2 > (cuts[-1] if cuts else 0) + 60]
        # a pause of 1.5 s or more closest to the target, else the longest pause nearby
        good = [(abs(mid - target), mid) for length, mid in near if length >= 1.5]
        cut = min(good)[1] if good else (max(near)[1] if near else target)
        cuts.append(round(cut, 3))
    return cuts


def plan(meta: dict, audio_bytes: int) -> list[list[float]]:
    dur = float(meta["duration"])
    n = count_for(dur, audio_bytes)
    edges = [0.0, *split_points(meta["lines"], dur, n), round(dur, 3)]
    return [[edges[i], edges[i + 1]] for i in range(len(edges) - 1)]


def read_meta(job_zip: Path) -> dict:
    with zipfile.ZipFile(job_zip) as z:
        return json.loads(z.read("job/lines.json"))


def state_path(rdir: Path) -> Path:
    return rdir / "parts.json"


def load_state(rdir: Path) -> dict:
    p = state_path(rdir)
    try:
        return json.loads(p.read_text()) if p.exists() else {}
    except json.JSONDecodeError:
        return {}


def save_state(rdir: Path, st: dict) -> None:
    rdir.mkdir(parents=True, exist_ok=True)
    tmp = state_path(rdir).with_suffix(".tmp")
    tmp.write_text(json.dumps(st, indent=1))
    tmp.replace(state_path(rdir))


def bounds_for(job_zip: Path, rdir: Path) -> list[list[float]]:
    """The job's parts (planned once, then kept)."""
    st = load_state(rdir)
    if st.get("bounds"):
        return st["bounds"]
    meta = read_meta(job_zip)
    with zipfile.ZipFile(job_zip) as z:
        size = z.getinfo("job/clip_audio.flac").file_size if "job/clip_audio.flac" in z.namelist() else 0
    st = {"bounds": plan(meta, size), "done": {}}
    save_state(rdir, st)
    return st["bounds"]


def part_meta(meta: dict, rid: str, t0: float, t1: float, last: bool) -> dict:
    """lines.json of one part: its lines (by where they start), times from 0, no names or paths of the user's."""
    def shift(x: dict) -> dict:
        return {**x, **{k: round(float(x[k]) - t0, 3) for k in TIME_KEYS if isinstance(x.get(k), (int, float))}}

    mine = [shift(l) for l in meta["lines"] if t0 <= float(l["start"]) < t1 or (last and float(l["start"]) >= t1)]
    keep = [{**r, "start": round(max(0.0, r["start"] - t0), 3), "end": round(min(t1 - t0, r["end"] - t0), 3)}
            for r in meta.get("keep_original") or [] if isinstance(r, dict) and r["end"] > t0 and r["start"] < t1]
    out = {**meta, "clip_id": rid, "video": f"{rid}.mkv", "stem": rid, "source": None, "subs": None,
           "start": round(float(meta.get("start") or 0) + t0, 3), "duration": round(t1 - t0, 3),
           "lines": mine, "keep_original": keep, "part": {"t0": t0, "t1": t1}}
    return out


def content_key(pm: dict) -> str:
    """What a part's dub is made from: a re-dub reuses a finished part whose key did not change."""
    ident = {k: pm.get(k) for k in KEY_FIELDS}
    ident.update(lines=pm["lines"], keep=pm.get("keep_original"), part=[pm["part"]["t0"], pm["part"]["t1"]])
    return hashlib.sha1(json.dumps(ident, sort_keys=True, ensure_ascii=False).encode()).hexdigest()[:16]


def _cut_audio(src: Path, dst: Path, t0: float, t1: float) -> None:
    """Sample-exact slice of the lossless clip audio (no re-timing)."""
    a, b = round(t0 * SR), round(t1 * SR)
    r = subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(src), "-af",
                        f"atrim=start_sample={a}:end_sample={b},asetpts=PTS-STARTPTS",
                        "-c:a", "flac", "-sample_fmt", "s16", "-compression_level", "8", str(dst)],
                       capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"cutting part audio failed: {r.stderr[-300:]}")


def package(job_zip: Path, rdir: Path, job_id: str, k: int) -> tuple[Path, str, str]:
    """The package of part k (made once; again when its content changed). Returns (zip, remote id, content key)."""
    bounds = bounds_for(job_zip, rdir)
    n = len(bounds)
    t0, t1 = bounds[k]
    rid = remote_id(job_id, k, n)
    meta = read_meta(job_zip)
    pm = part_meta(meta, rid, t0, t1, k == n - 1)
    key = content_key(pm)
    out = rdir / f"{rid}_job.zip"
    stamp = rdir / f"{rid}_job.key"
    if out.exists() and stamp.exists() and stamp.read_text() == key and zipfile.is_zipfile(out):
        return out, rid, key
    rdir.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="part_", dir=rdir))
    try:
        with zipfile.ZipFile(job_zip) as z:
            names = z.namelist()
            part_zip = tmp / out.name
            with zipfile.ZipFile(part_zip, "w", zipfile.ZIP_DEFLATED) as w:
                for name in names:
                    if name == "job/lines.json":
                        w.writestr(name, json.dumps(pm, ensure_ascii=False, indent=1))
                    elif name == "job/clip_audio.flac":
                        if n == 1:
                            w.writestr(z.getinfo(name), z.read(name), compress_type=zipfile.ZIP_STORED)
                        else:
                            whole = tmp / "whole.flac"
                            with z.open(name) as f, whole.open("wb") as g:
                                shutil.copyfileobj(f, g, 1 << 20)
                            cut = tmp / "cut.flac"
                            _cut_audio(whole, cut, t0, t1)
                            whole.unlink()
                            w.write(cut, name, compress_type=zipfile.ZIP_STORED)
                    else:
                        with z.open(name) as f, w.open(z.getinfo(name).filename, "w") as g:
                            shutil.copyfileobj(f, g, 1 << 20)
        part_zip.replace(out)
        stamp.write_text(key)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return out, rid, key


def finished(rdir: Path, k: int, key: str) -> Path | None:
    """Part k's kept results when they were made from exactly this content and are complete."""
    d = load_state(rdir).get("done", {}).get(str(k))
    if not d or d.get("key") != key or d.get("partial"):
        return None
    p = Path(d["results"])
    return p if p.exists() and zipfile.is_zipfile(p) else None


def keep_results(rdir: Path, k: int, key: str, results: Path) -> Path:
    """Keep part k's results (finished or partial) under the job's remote dir."""
    with zipfile.ZipFile(results) as z:
        rep = json.loads(z.read("results/report.json"))
    dest = rdir / f"part{k + 1:02d}_results.zip"
    if results.resolve() != dest.resolve():
        shutil.copy2(results, dest)
    st = load_state(rdir)
    st.setdefault("done", {})[str(k)] = {"key": key, "results": str(dest), "partial": bool(rep.get("partial")),
                                          "dub_end": rep.get("dub_end")}
    save_state(rdir, st)
    return dest


def _shift_line(l: dict, t0: float) -> dict:
    out = {**l, **{k: round(float(l[k]) + t0, 3) for k in TIME_KEYS if isinstance(l.get(k), (int, float))}}
    if isinstance(l.get("placed"), dict) and isinstance(l["placed"].get("start"), (int, float)):
        out["placed"] = {**l["placed"], "start": round(l["placed"]["start"] + t0, 3)}
    return out


def merge(job_zip: Path, rdir: Path, results: list[Path | None], dest: Path) -> Path | None:
    """One results zip (the clip's own id, times of the whole clip) from the parts' results in order: every finished
    part, then the finished chunks of the first unfinished one. None when nothing is finished yet."""
    meta = read_meta(job_zip)
    bounds = bounds_for(job_zip, rdir)
    n = len(bounds)
    reps, zips = [], []
    for k, rz in enumerate(results):
        if rz is None:
            break
        with zipfile.ZipFile(rz) as z:
            rep = json.loads(z.read("results/report.json"))
        if not rep.get("chunks"):
            break
        reps.append(rep)
        zips.append(rz)
        if rep.get("partial"):
            break
    if not reps:
        return None
    if n == 1:  # one part: only the names go back
        rep = {**reps[0], "clip_id": meta["clip_id"], "video": meta["video"], "start": meta["start"]}
        return _rezip(zips[0], rep, dest, {})
    complete = len(reps) == n and not reps[-1].get("partial")
    chunks, lines, sessions, speakers, renames = [], [], [], {}, {}
    lists: dict[str, list] = {}
    dicts: dict[str, dict] = {}
    for k, rep in enumerate(reps):
        t0 = bounds[k][0]
        for c in sorted(rep["chunks"], key=lambda c: c["index"]):
            name = f"p{k + 1:02d}_{c['mix']}"
            renames[(k, f"results/chunks/{c['mix']}")] = f"results/chunks/{name}"
            chunks.append({**c, "index": len(chunks), "mix": name, "start": round(c["start"] + t0, 3),
                           "end": round(c["end"] + t0, 3), "part": k + 1})
        lines += [_shift_line(l, t0) for l in rep.get("lines") or []]
        sessions += [{**s, "key": f"p{k + 1}:{i}"} for i, s in enumerate(rep.get("sessions") or [])]
        for s in rep.get("speakers") or []:
            if s.get("name") and (s["name"] not in speakers or (s.get("bank") and not speakers[s["name"]].get("bank"))):
                speakers[s["name"]] = s
        for key, v in rep.items():
            if isinstance(v, list) and key not in ("chunks", "lines", "sessions", "speakers", "keep_original"):
                lists.setdefault(key, []).extend(v)
            elif isinstance(v, dict) and key not in ("devices", "timings", "stages"):
                dicts.setdefault(key, {}).update(v)
    done_ids = {l["id"] for l in lines}
    for k in range(len(reps), n):  # parts not run yet: their lines as prepared, pending
        t0, t1 = bounds[k]
        lines += [{**l, "pending": True} for l in meta["lines"]
                  if l["id"] not in done_ids and (t0 <= float(l["start"]) < t1 or (k == n - 1 and float(l["start"]) >= t1))]
    last = reps[-1]
    made = sum(r.get("chunks_total") or len(r["chunks"]) for r in reps)
    total = made + max(1, round(made / len(reps))) * (n - len(reps))
    dub_end = bounds[len(reps) - 1][0] + float(last.get("dub_end") or 0)
    rep = {**reps[0], **lists, **dicts, "clip_id": meta["clip_id"], "video": meta["video"], "start": meta["start"],
           "duration": meta["duration"], "full": bool(meta.get("full")), "partial": not complete,
           "dub_end": round(meta["duration"] if complete else dub_end, 3), "chunks": chunks,
           "chunks_total": total, "lines": sorted(lines, key=lambda l: l["id"]),
           "sessions": sessions, "speakers": list(speakers.values()), "keep_original": meta.get("keep_original") or [],
           "parts": {"total": n, "finished": len(reps) - (1 if last.get("partial") else 0),
                     "bounds": bounds}, "gpu": last.get("gpu"), "devices": last.get("devices")}
    return _rezip_many(zips, bounds, rep, dest, renames)


def _rezip(src: Path, rep: dict, dest: Path, renames: dict) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".tmp")
    with zipfile.ZipFile(src) as z, zipfile.ZipFile(tmp, "w", zipfile.ZIP_STORED) as w:
        for i in z.infolist():
            if i.filename == "results/report.json":
                continue
            with z.open(i) as f, w.open(renames.get(i.filename, i.filename), "w") as g:
                shutil.copyfileobj(f, g, 1 << 20)
        w.writestr("results/report.json", json.dumps(rep, ensure_ascii=False, indent=1))
    tmp.replace(dest)
    return dest


def _rezip_many(zips: list[Path], bounds: list[list[float]], rep: dict, dest: Path, renames: dict) -> Path:
    """Chunks of every part (renamed), the joined vocals (each part padded / cut to its length), the report."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".tmp")
    work = Path(tempfile.mkdtemp(prefix="merge_", dir=dest.parent))
    try:
        vocals, written = [], set()
        with zipfile.ZipFile(tmp, "w", zipfile.ZIP_STORED) as w:
            for k, zp in enumerate(zips):
                with zipfile.ZipFile(zp) as z:
                    for i in z.infolist():
                        nm = i.filename
                        if (k, nm) in renames:
                            with z.open(i) as f, w.open(renames[(k, nm)], "w") as g:
                                shutil.copyfileobj(f, g, 1 << 20)
                        elif nm == "results/vocals.flac":
                            v = work / f"v{k}.flac"
                            with z.open(i) as f, v.open("wb") as g:
                                shutil.copyfileobj(f, g, 1 << 20)
                            vocals.append((v, bounds[k][1] - bounds[k][0]))
                        elif nm not in written and not nm.startswith(("results/chunks/", "results/report.json")) \
                                and not nm.endswith("/"):
                            written.add(nm)
                            with z.open(i) as f, w.open(nm, "w") as g:
                                shutil.copyfileobj(f, g, 1 << 20)
            if vocals:
                joined = work / "vocals.flac"
                ins, flt = [], []
                for i, (v, length) in enumerate(vocals):
                    ins += ["-i", str(v)]
                    flt.append(f"[{i}:a]apad,atrim=end_sample={round(length * SR)},asetpts=PTS-STARTPTS[a{i}]")
                flt.append("".join(f"[a{i}]" for i in range(len(vocals))) + f"concat=n={len(vocals)}:v=0:a=1[out]")
                r = subprocess.run(["ffmpeg", "-v", "error", "-y", *ins, "-filter_complex", ";".join(flt), "-map",
                                    "[out]", "-c:a", "flac", "-sample_fmt", "s16", str(joined)],
                                   capture_output=True, text=True)
                if r.returncode == 0:
                    w.write(joined, "results/vocals.flac")
            w.writestr("results/report.json", json.dumps(rep, ensure_ascii=False, indent=1))
        tmp.replace(dest)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return dest

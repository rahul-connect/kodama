"""Drives a job through its states with the existing engine commands.

queued -> preparing (`prepare`) -> waiting_gpu (GPU provider: manual = export the job zip;
    colab / kaggle = run it remotely: waiting_gpu while the GPU is allocated and set up,
    dubbing while the worker runs, then the results are downloaded and imported by themselves)
waiting_gpu / partial --import results--> dubbing -> assembling (`assemble`)
    -> partial (results not finished)  |  -> evaluating (`evaluate`, optional) -> done

Each step runs as a subprocess (its output goes to <app-data>/logs/<job>.log). While it
runs, the job is watched: pause or cancel from another process stops the step. A step
that was interrupted by a crash is re-run after `resume` (every step is cached/idempotent).
$DUBPOC_STEP_RUNNER (a script taking "<command> <args...>") replaces `python -m dubpoc.<command>`;
the tests use it to run the steps with an offline LLM.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import zipfile
from pathlib import Path

from ..paths import DATA_ROOT
from ..providers import gpu as gpus
from ..providers.remote import RemoteGPU
from .appdata import logs_dir
from . import timings
from .events import ErrorInfo
from .states import InvalidTransition, State
from .store import Job, Store
from .usage import Meter

S = State


class Stopped(Exception):
    """The job was paused or cancelled while a step ran."""


def clip_id_for(file: str, options: dict) -> str:
    stem = Path(file).stem
    if options.get("full", True):
        return f"{stem}_full"
    from ..clips import clip_id  # noqa: PLC0415
    from ..prepare import parse_time  # noqa: PLC0415

    return clip_id(stem, parse_time(options["start"]))


def prepare_args(job: Job) -> list[str]:
    o = job.options
    a = ["--video", job.file]
    a += ["--full"] if o.get("full", True) else ["--start", str(o["start"]), "--duration", str(o["duration"])]
    for r in o.get("keep_original") or []:
        a += ["--keep-original", r]
    if o.get("sub_track") is not None:
        a += ["--sub-track", str(o["sub_track"])]
    if o.get("subs"):
        a += ["--subs", o["subs"]]
    if o.get("series"):
        a += ["--series", o["series"]]
    return a


KNOWN = [  # (pattern in the step's output, code, message, action)
    (r"GEMINI_API_KEY missing", "llm_key_missing", "No Gemini API key.",
     "Put GEMINI_API_KEY=... in .env (free at aistudio.google.com), then start the job again."),
    (r"'ffmpeg' not found|'ffprobe' not found", "ffmpeg_missing", "ffmpeg is not installed.",
     "Install it (macOS: `brew install ffmpeg`), then start the job again."),
    (r"Video not found", "video_missing", "The video file is gone.", "Put it back, or create a new job for it."),
    (r"No dialogue lines|No subtitle", "no_subtitles", "No usable subtitles were found in this video.",
     "Add an external subtitle file next to the video (same name, .srt/.ass), then start again."),
    (r"no provider answered", "llm_unavailable", "No LLM provider answered (overloaded or out of quota).",
     "Start the job again later, or add a Groq key in .env as a fallback."),
]


class Runner:
    def __init__(self, store: Store, meter: Meter | None = None, echo: bool = True,
                 stop: threading.Event | None = None):
        self.store, self.meter, self.echo = store, meter or Meter(store.path), echo
        self.stop = stop or threading.Event()  # set by the API server on shutdown: stop watching, keep the state

    # ------------------------------------------------------------------ helpers
    def say(self, msg: str) -> None:
        if self.echo:
            print(msg, flush=True)

    def move(self, job: Job, to: State, expect: State, note: str | None = None, **fields) -> Job:
        try:
            return self.store.transition(job.id, to, note, expect=expect, **fields)
        except InvalidTransition as e:
            raise Stopped(str(e)) from e

    def fail(self, job_id: str, err: ErrorInfo) -> Job:
        self.say(f"FAILED: {err.message}\n  -> {err.action}")
        return self.store.transition(job_id, S.FAILED, err.code, error=err, owner_pid=None)

    def step(self, job: Job, cmd: str, args: list[str], expect: State) -> tuple[int, str]:
        """Run one engine command; stop it if the job leaves `expect` (paused / cancelled)."""
        runner = os.environ.get("DUBPOC_STEP_RUNNER")
        full = [sys.executable, runner, cmd, *args] if runner else [sys.executable, "-m", f"dubpoc.{cmd}", *args]
        log = logs_dir() / f"{job.id}.log"
        self.say(f"  {cmd} ... (log: {log})")
        with log.open("a") as f:
            f.write(f"\n===== {time.strftime('%Y-%m-%d %H:%M:%S')} {cmd} {' '.join(args)}\n")
            f.flush()
            start = f.tell()
            p = subprocess.Popen(full, stdout=f, stderr=subprocess.STDOUT, cwd=DATA_ROOT,
                                 env={**os.environ, "PYTHONUNBUFFERED": "1"})
            while p.poll() is None:
                time.sleep(1)
                if self.stop.is_set():  # the engine is shutting down: pause, so `resume` redoes this step
                    p.terminate()
                    p.wait(30)
                    self.store.transition(job.id, S.PAUSED, "engine stopped", owner_pid=None)
                    raise Stopped(f"{cmd} stopped: the engine is shutting down")
                if self.store.get(job.id).state != expect:
                    p.terminate()
                    p.wait(30)
                    raise Stopped(f"{cmd} stopped: the job was {self.store.get(job.id).state.value}")
        text = log.read_bytes()[start:].decode(errors="replace")  # start is a byte offset (remote logs hold non-ASCII)
        return p.returncode, text

    def step_error(self, cmd: str, code: int, out: str, job: Job) -> ErrorInfo:
        for pat, c, msg, action in KNOWN:
            if re.search(pat, out):
                return ErrorInfo(c, msg, action)
        tail = " | ".join(l.strip() for l in out.strip().splitlines()[-3:])[-300:]
        return ErrorInfo(f"{cmd}_failed", f"{cmd} stopped with an error: {tail}",
                         f"See {logs_dir() / (job.id + '.log')}, fix the cause, then `uv run job start {job.id}`.")

    # ------------------------------------------------------------------ steps
    def run(self, job_id: str) -> Job:
        """Advance the job as far as this machine can take it right now."""
        try:
            while True:
                j = self.store.get(job_id)
                if j.state == S.QUEUED:
                    prov = gpus.get(j.gpu_provider)
                    if isinstance(prov, gpus.NotImplementedGPU):  # say so before any work is done
                        return self.fail(j.id, prov._err())
                    if isinstance(prov, RemoteGPU):
                        prov.check()  # tool / token missing: fail now, not after prepare
                    self.move(j, S.PREPARING, S.QUEUED, owner_pid=os.getpid())
                elif j.state == S.PREPARING:
                    self.do_prepare(j)
                elif j.state == S.WAITING_GPU:
                    return self.do_gpu(j)
                elif j.state == S.DUBBING and j.progress.get("remote") and not j.progress.get("results_zip"):
                    return self.do_gpu(j)  # re-attach to a remote run (after a disconnect or pause)
                elif j.state in (S.DUBBING, S.ASSEMBLING):
                    zp = j.progress.get("results_zip")
                    if not zp:
                        return self.fail(j.id, ErrorInfo("results_missing", "The imported results are not known.",
                                                         f"Import them again: `uv run job import-results {j.id} <zip>`."))
                    self.do_assemble(j, Path(zp))
                elif j.state == S.EVALUATING:
                    self.do_evaluate(j)
                else:  # done, partial, paused, failed: nothing to do here
                    return j
        except Stopped as e:
            self.say(f"Stopped: {e}")
            return self.store.get(job_id)
        except gpus.GPUProviderError as e:
            nxt = self.fallback(job_id, e.err)
            if nxt:
                return self.run(job_id)  # the same job, now on the next provider of options["gpu_fallback"]
            return self.fail(job_id, e.err)

    FALLBACK_CODES = {"gpu_auth_missing", "gpu_auth_expired", "gpu_quota_exhausted", "gpu_unavailable", "gpu_terms",
                      "gpu_account", "provider_not_implemented"}

    def fallback(self, job_id: str, err: ErrorInfo) -> str | None:
        """When a GPU provider cannot run the job at all (no login, no quota, no GPU, tool missing) and the
        job lists fallbacks (options["gpu_fallback"]), switch to the next one not tried yet. Only before a
        remote run has started dubbing, so a running GPU session is never abandoned."""
        j = self.store.get(job_id)
        if not (err.code in self.FALLBACK_CODES or err.code.endswith("_cli_missing")):
            return None
        if j.state not in (S.QUEUED, S.PREPARING, S.WAITING_GPU):
            return None
        tried = list(j.progress.get("gpu_tried") or []) + [j.gpu_provider]
        nxt = next((p for p in j.options.get("gpu_fallback") or [] if p not in tried and p in gpus.PROVIDERS), None)
        if not nxt:
            return None
        old, new = gpus.get(j.gpu_provider).label, gpus.get(nxt).label
        self.say(f"  {old}: {err.message} -> trying {new}")
        self.store.bus.warning(j.id, "gpu_fallback", f"{old}: {err.message} Trying {new} instead.")
        progress = {k: v for k, v in j.progress.items() if k != "remote"}
        self.store.update(j.id, gpu_provider=nxt, progress={**progress, "gpu_tried": tried})
        return nxt

    def do_prepare(self, j: Job) -> None:
        self.store.update(j.id, owner_pid=os.getpid())
        self.store.bus.progress(j.id, "preparing", message="subtitles, voice timing, dub script, speakers")
        code, out = self.step(j, "prepare", prepare_args(j), S.PREPARING)
        if code:
            self.fail(j.id, self.step_error("prepare", code, out, j))
            raise Stopped("prepare failed")
        if m := re.search(r"Wrote output/(\S+)_job\.zip", out):
            self.store.update(j.id, clip_id=m[1])
        self.move(self.store.get(j.id), S.WAITING_GPU, S.PREPARING, "prepared", owner_pid=None)

    def do_gpu(self, j: Job) -> Job:
        zp = DATA_ROOT / "output" / f"{j.clip_id}_job.zip"
        prov = gpus.get(j.gpu_provider)
        if isinstance(prov, RemoteGPU):
            return self.do_remote(j, prov, zp)
        msg = prov.submit(j, zp)
        self.store.bus.progress(j.id, "waiting_gpu", message=msg.splitlines()[0])
        self.say(msg)
        return j

    # ------------------------------------------------------------------ remote GPU (M2)
    def remote_dir(self, j: Job) -> Path:
        return DATA_ROOT / "output" / "remote" / j.id

    def set_remote(self, j: Job, h: dict) -> Job:
        keep = {k: v for k, v in h.items() if k != "new_log"}
        return self.store.update(j.id, progress={**self.store.get(j.id).progress, "remote": keep})

    def do_remote(self, j: Job, prov: RemoteGPU, job_zip: Path) -> Job:
        """Start (or re-attach to) the remote run, follow it, import its results by itself."""
        h = j.progress.get("remote")
        rdir = self.remote_dir(j)
        cache = rdir / "progress_cache.tgz"
        if not h or h.get("provider") != prov.id or h.get("closed"):
            if not job_zip.exists():
                raise gpus.GPUProviderError(ErrorInfo("job_zip_missing", f"The job zip {job_zip.name} is missing.",
                                                      f"Prepare the job again: `uv run job start {j.id}`."))
            self.say(f"  {prov.label}: starting" + (" (resuming from the saved progress cache)" if cache.exists() else ""))
            self.store.bus.progress(j.id, "waiting_gpu", message=f"{prov.label}: allocating a GPU")
            h = prov.start(j, job_zip, cache if cache.exists() else None)
            h["attempt"] = (j.progress.get("remote") or {}).get("attempt", 0) + 1
            j = self.set_remote(j, h)
            self.say(f"  {prov.label}: started ({h.get('session') or h.get('kernel')})")
        else:
            self.say(f"  {prov.label}: re-attaching to {h.get('session') or h.get('kernel')}")
        log = logs_dir() / f"{j.id}.log"
        last = None
        while True:
            cur = self.store.get(j.id)
            if cur.state not in (S.WAITING_GPU, S.DUBBING):
                if cur.state == S.FAILED:  # cancelled: stop paying for the GPU
                    prov.release(cur, h)
                    self.set_remote(cur, {**h, "closed": True})
                    raise Stopped("cancelled: the remote GPU was released")
                raise Stopped(f"the job was {cur.state.value}; the remote run goes on (`uv run job resume {j.id}` re-attaches)")
            h = prov.poll(cur, h)
            self.set_remote(cur, h)  # first: whatever happens next, the handle is not lost
            if h.get("new_log"):
                with log.open("a") as f:
                    f.write("\n".join(h["new_log"]) + "\n")
                for line in h["new_log"]:
                    if line.startswith(("[chunk]", "[job]", "[gpu]", "== remote_state", "[rewrite]", "SETUP total")) or "FAILED" in line:
                        self.say(f"    {line[:160]}")
            rs = h.get("remote_state", "")
            if rs == "dubbing" and cur.state == S.WAITING_GPU:
                cur = self.move(cur, S.DUBBING, S.WAITING_GPU, f"{prov.id}: dubbing")
            now = (rs, h.get("chunk"), h.get("chunks"))
            if now != last:
                last = now
                stage = "dubbing" if cur.state == S.DUBBING else "waiting_gpu"
                self.store.bus.progress(j.id, stage, h.get("chunk") if h.get("chunks") else None, h.get("chunks"),
                                        message=f"{prov.label}: {rs}")
            # Colab: keep a copy of the progress cache after every finished chunk (a lost VM resumes from it)
            if prov.id == "colab" and h.get("chunk") and h["chunk"] > h.get("cache_chunk", 0) and rs == "dubbing":
                if prov.save_cache(cur, h, cache):
                    h["cache_chunk"] = h["chunk"]
            self.set_remote(cur, h)
            if rs == "done" or rs == "finished" or rs.startswith("failed") or rs == "lost":
                return self.remote_finished(self.store.get(j.id), prov, h, cache)
            if self.stop.wait(prov.poll_s):  # shutdown: the remote run goes on; the next start re-attaches
                raise Stopped("the engine is shutting down; the remote run goes on")

    def collect(self, job_id: str) -> tuple[Job, str]:
        """Check a remote run once, without waiting: import its results if it has finished."""
        j = self.store.get(job_id)
        h = j.progress.get("remote")
        if not h or h.get("closed"):
            return j, "no remote run to collect" + (" (its results were already imported)" if h else "")
        if j.state not in (S.WAITING_GPU, S.DUBBING):
            return j, f"the job is {j.state.value}"
        prov = gpus.get(h["provider"])
        if not isinstance(prov, RemoteGPU):
            return j, f"{h['provider']} is not a remote provider"
        h = prov.poll(j, h)
        self.set_remote(j, h)
        if h.get("new_log"):
            with (logs_dir() / f"{j.id}.log").open("a") as f:
                f.write("\n".join(h["new_log"]) + "\n")
        rs = h.get("remote_state", "")
        if rs == "done" or rs == "finished" or rs.startswith("failed") or rs == "lost":
            try:
                return self.remote_finished(self.store.get(j.id), prov, h, self.remote_dir(j) / "progress_cache.tgz"), "finished"
            except gpus.GPUProviderError as e:
                return self.fail(j.id, e.err), "failed"
            except Stopped:
                return self.store.get(j.id), "finished"
        where = h.get("kaggle_status") or rs
        prog = f", chunk {h['chunk']}/{h['chunks']}" if h.get("chunks") else ""
        return self.store.get(j.id), f"still running on {prov.label}: {where}{prog}"

    def attach(self, job_id: str, provider: str, run_ref: str) -> Job:
        """Link a job that is waiting for its GPU to a remote run started elsewhere (e.g. by hand)."""
        j = self.store.get(job_id)
        if j.state != S.WAITING_GPU:
            raise InvalidTransition(j.id, j.state, S.DUBBING)
        h = {"provider": provider, "clip": j.clip_id, "started": time.time(), "chunk": 0, "chunks": None,
             "remote_state": "queued", "attempt": 1, "attached": True}
        if provider == "kaggle":
            h.update(kernel=run_ref, log_len=0)
        else:
            h.update(session=run_ref, offset=0, cache_chunk=0)
        self.store.update(j.id, gpu_provider=provider)
        return self.set_remote(j, h)

    def remote_finished(self, j: Job, prov: RemoteGPU, h: dict, cache: Path) -> Job:
        rdir = self.remote_dir(j) / f"run{h.get('attempt', 1)}"
        zp = prov.fetch(j, h, rdir) if h.get("remote_state") != "lost" else None
        rs = h.get("remote_state", "")
        report = None
        if zp:
            try:
                report = gpus.read_results(zp, j.clip_id)
            except gpus.GPUProviderError:
                zp = None
        wanted = bool(report and not report.get("partial") and report.get("rewrite_requests")
                      and not prov.keys_on_gpu and not h.get("second_pass"))
        # keep the cache: for a resume, the second pass, or (Colab) a later re-dub of a few lines
        if rs != "lost" and (rs != "done" or wanted or prov.id == "colab"):
            prov.save_cache(j, h, cache)
        if rs != "lost":
            prov.release(j, h)
        run_id = f"{h.get('session') or h.get('kernel')}:{h.get('attempt')}"
        measured = None
        if h.get("units_before") is not None and (after := prov.balance()):
            measured = round(h["units_before"] - after["units"], 3)
            if measured > 0:  # the provider's own count (other use of the account in the meantime is included)
                self.meter.record_units(prov.id, measured, j.id, f"measured:{run_id}")
                h["units_used"] = measured
            else:  # not billed yet (or the balance was topped up): fall back to the estimate
                measured = None
        h["units_measured"] = measured is not None
        if h.get("started"):  # GPU time the worker's own report does not see (allocation, setup, packing)
            end = h.get("ended") or time.time()
            begin = h.get("running_since") or h["started"]
            wall_h = max(0.0, end - begin) / 3600
            worker_h = sum(float(s.get("minutes") or 0) for s in (report or {}).get("sessions", [])[-1:]) / 60
            if (extra := wall_h - worker_h) > 0.01:
                self.meter.record_gpu(prov.id, extra, (report or {}).get("gpu"), j.id,
                                      f"remote-overhead:{run_id}", units=measured is None)
        h = {**h, "closed": True}
        j = self.set_remote(j, h)
        if note := prov.usage_note():
            self.store.bus.progress(j.id, j.state.value, message=f"{prov.label} usage: {note}")
            self.say(f"  {prov.label} usage: {note}")
        if wanted:
            from .. import rewrite_requests  # noqa: PLC0415

            self.say(f"  {len(report['rewrite_requests'])} line(s) need a rewrite; asking the LLM on this Mac")
            cands = rewrite_requests.answer(report, self.say)
            if cands:
                job_zip = self.remote_dir(j) / f"{j.clip_id}_job_pass2.zip"
                shutil.copy2(DATA_ROOT / "output" / f"{j.clip_id}_job.zip", job_zip)
                with zipfile.ZipFile(job_zip, "a") as z:
                    z.writestr("job/rewrite_candidates.json", json.dumps(cands, ensure_ascii=False, indent=1))
                self.store.bus.progress(j.id, j.state.value, message="second GPU pass: regenerating rewritten lines")
                self.say("  second GPU pass: only the rewritten lines are generated again")
                h2 = prov.start(j, job_zip, cache if cache.exists() else None)
                h2.update(attempt=h.get("attempt", 1) + 1, second_pass=True, first_results=str(zp))
                self.set_remote(j, h2)
                return self.do_remote(self.store.get(j.id), prov, job_zip)
        if not zp and h.get("second_pass") and h.get("first_results"):
            zp = Path(h["first_results"])  # the second pass failed: the first one is still a full dub
            self.store.bus.warning(j.id, "second_pass_failed", "The rewrite pass failed; using the first results.")
        if zp:
            if rs != "done":
                self.store.bus.warning(j.id, "remote_partial", f"{prov.label}: the run stopped ({rs}); importing what is finished")
            return self.import_results(j.id, zp)
        if rs == "lost" or rs.startswith("failed"):
            why = h.get("lost_reason") or rs
            raise gpus.GPUProviderError(ErrorInfo(
                "gpu_run_lost" if rs == "lost" else "gpu_run_failed",
                f"{prov.label}: the remote run {'was lost' if rs == 'lost' else 'stopped'} before any chunk was finished ({why}).",
                f"See {logs_dir() / (j.id + '.log')}. `uv run job start {j.id}` starts it again"
                + (" from the saved progress cache." if cache.exists() else ".")))
        raise gpus.GPUProviderError(ErrorInfo("results_missing", f"{prov.label}: the run ended but no results came back ({rs}).",
                                              f"See {logs_dir() / (j.id + '.log')}; `uv run job start {j.id}` tries again."))

    def import_results(self, job_id: str, zip_path: Path) -> Job:
        j = self.store.get(job_id)
        if j.state not in (S.WAITING_GPU, S.PARTIAL, S.DUBBING):
            raise InvalidTransition(j.id, j.state, S.DUBBING)
        try:
            report = gpus.read_results(zip_path, j.clip_id)
        except gpus.GPUProviderError as e:
            self.store.bus.error(j.id, e.err)
            raise
        measured = bool((j.progress.get("remote") or {}).get("units_measured"))
        hours = gpus.record_gpu_hours(self.meter, j.gpu_provider, j, report, units=not measured)
        done, total = len(report["chunks"]), report.get("chunks_total") or len(report["chunks"])
        prog = {"stage": "dubbing", "chunk": done, "chunks": total, "results_zip": str(zip_path.resolve()),
                "dub_end": report.get("dub_end"), "gpu_hours_added": round(hours, 2)}
        for k in ("remote", "plan", "redub_lines", "gpu_tried"):
            if j.progress.get(k):
                prog[k] = j.progress[k]
        if j.state != S.DUBBING:
            j = self.move(j, S.DUBBING, j.state, "results imported", progress=prog)
        else:
            j = self.store.update(j.id, progress=prog)
        self.store.bus.progress(j.id, "dubbing", done, total)
        self.say(f"Imported {zip_path.name}: {done} of {total} chunks, {hours:.2f} GPU h counted.")
        return self.run(j.id)

    def do_assemble(self, j: Job, zip_path: Path) -> None:
        if j.state == S.DUBBING:
            j = self.move(j, S.ASSEMBLING, S.DUBBING, owner_pid=os.getpid())
        else:
            self.store.update(j.id, owner_pid=os.getpid())
        self.store.bus.progress(j.id, "assembling")
        code, out = self.step(j, "assemble", ["--results", str(zip_path)], S.ASSEMBLING)
        if code:
            self.fail(j.id, self.step_error("assemble", code, out, j))
            raise Stopped("assemble failed")
        m = re.search(r"Wrote (output/\S+\.mkv)", out)
        mkv = str(DATA_ROOT / m[1]) if m else None
        if mkv and j.output_dir:
            mkv = self.deliver(j, Path(mkv))
        if "_partial" in (m[1] if m else "") or j.progress.get("chunk", 0) < (j.progress.get("chunks") or 0):
            self.move(j, S.PARTIAL, S.ASSEMBLING, "partial dub", output=mkv, owner_pid=None)
            self.store.bus.finished(j.id, mkv, partial=True)
            self.say(f"Partial dub (up to {j.progress.get('dub_end') or 0:.0f} s): {mkv}")
            raise Stopped("partial: waiting for more GPU results")
        self.move(j, S.EVALUATING, S.ASSEMBLING, output=mkv)

    def record_timings(self, j: Job) -> None:
        """Keep this run's real times for the next re-dub estimate (core/timings.py)."""
        try:
            rep = DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "results" / "report.json"
            report = json.loads(rep.read_text()) if rep.exists() else None
            timings.record(j, self.store.history(j.id), report, j.progress.get("redub_lines"))
        except Exception as e:  # noqa: BLE001 - only the estimate depends on it
            self.say(f"  (run times not saved: {e})")

    def add_to_library(self, j: Job) -> None:
        """The series' voice library gets this dub's clean lines (core/voicelib.py; no GPU)."""
        from . import review, voicelib  # noqa: PLC0415

        try:
            name = review.series(j)["name"]
            added = voicelib.add_clip(DATA_ROOT / "work" / "clips" / (j.clip_id or "-"), name)
            if added:
                self.say(f"Voice library ({name}): " + ", ".join(f"{c} +{s:.1f} s" for c, s in added.items()))
        except Exception as e:  # noqa: BLE001 - the dub is done either way
            self.say(f"  (voice library not updated: {e})")

    def deliver(self, j: Job, mkv: Path) -> str:
        """Copy to the job's output folder as '<name> [EN dub].mkv' (PRODUCT_SPEC §5.2)."""
        d = Path(j.output_dir)
        d.mkdir(parents=True, exist_ok=True)
        dest = d / f"{Path(j.file).stem} [EN dub]{' (partial)' if '_partial' in mkv.name else ''}.mkv"
        tmp = dest.with_name(f".{dest.name}.part")
        shutil.copy2(mkv, tmp)
        tmp.replace(dest)  # a new file, not rewritten in place: a player that has the old one open keeps working
        return str(dest)

    def do_evaluate(self, j: Job) -> None:
        self.store.update(j.id, owner_pid=os.getpid())
        if j.options.get("evaluate", True) and j.output:
            self.store.bus.progress(j.id, "evaluating")
            src = DATA_ROOT / "output" / f"{j.clip_id}_dubbed.mkv"
            out_dir = DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "eval"  # per clip: the review reads it
            code, out = self.step(j, "evaluate", [str(src if src.exists() else j.output), "--out", str(out_dir)],
                                  S.EVALUATING)
            if code:  # the dub itself is fine: a failed evaluation is a warning, not a failed job
                self.store.bus.warning(j.id, "evaluate_failed", self.step_error("evaluate", code, out, j).message)
        self.move(self.store.get(j.id), S.DONE, S.EVALUATING, owner_pid=None)
        self.record_timings(self.store.get(j.id))
        self.add_to_library(self.store.get(j.id))
        self.store.bus.finished(j.id, j.output)
        self.say(f"Done: {j.output}")

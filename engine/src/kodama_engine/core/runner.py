"""Drives a job through its states with the existing engine commands.

queued -> preparing (`prepare`) -> waiting_gpu (GPU provider: manual = export the job zip;
    colab / kaggle = run it remotely: waiting_gpu while the GPU is allocated and set up,
    dubbing while the worker runs, then the results are downloaded and imported by themselves)
waiting_gpu / partial --import results--> dubbing -> assembling (`assemble`)
    -> partial (results not finished)  |  -> evaluating (`evaluate`, optional) -> done

Each step runs as a subprocess (its output goes to <app-data>/logs/<job>.log). While it
runs, the job is watched: pause or cancel from another process stops the step. A step
that was interrupted by a crash is re-run after `resume` (every step is cached/idempotent).
$KODAMA_STEP_RUNNER (a script taking "<command> <args...>") replaces `python -m kodama_engine.<command>`;
the tests use it to run the steps with an offline LLM.
"""

from __future__ import annotations

import dataclasses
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
from ..providers.remote import GPU_FLAG, RemoteGPU
from .appdata import logs_dir
from . import colab_share, lifecycle, parts, timings
from .events import ErrorInfo
from .states import InvalidTransition, State, can
from .store import Job, Store
from .usage import Meter

MOVED_TO_KAGGLE = "<moved to kaggle>"
OFFLINE_NOTICE = "Waiting for internet… (the GPU keeps working)"

S = State


_PARTS_LOCK = threading.Lock()  # parts' state file: the job thread and background downloads both write it


class Background:
    """A transfer that runs while the GPU works on the next part (M8c): its own store connection; the result is
    read with `result()` (waits)."""

    def __init__(self, fn, name: str):
        self._out = None
        self._t = threading.Thread(target=self._run, args=(fn,), name=name, daemon=True)
        self._t.start()

    def _run(self, fn) -> None:
        try:
            self._out = fn()
        except Exception:  # noqa: BLE001 - a failed overlap is redone the normal way
            self._out = None

    def done(self) -> bool:
        return not self._t.is_alive()

    def result(self, timeout: float | None = None):
        self._t.join(timeout)
        return self._out


class NeedInternet(Exception):
    """A network step cannot go on while this computer is offline: the job waits (M8c), nothing is released."""


class Stopped(Exception):
    """The job was paused or cancelled while a step ran."""


def clip_id_for(file: str, options: dict) -> str:
    stem = Path(file).stem
    subs = "_subs" if options.get("mode") == "subtitles" else ""
    if options.get("full", True):
        return f"{stem}_full{subs}"
    from ..clips import clip_id  # noqa: PLC0415
    from ..prepare import parse_time  # noqa: PLC0415

    return clip_id(stem, parse_time(options["start"])) + subs


def llm_env(job: Job) -> dict:
    """M7e: this job's answer to "the best model isn't available" (POST /v1/jobs/{id}/llm-choice) for its steps."""
    o = job.options
    return {k: v for k, v in (("KODAMA_LLM_POLICY", o.get("llm_policy")), ("KODAMA_LLM_FIRST", o.get("llm_first"))) if v}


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
    if o.get("audio_track") is not None:
        a += ["--audio-track", str(o["audio_track"])]
    if o.get("source_language"):
        a += ["--source-language", o["source_language"]]
    if o.get("dub_anyway"):
        a += ["--dub-anyway"]
    if (getattr(job, "progress", None) or {}).get("improve"):  # M7e "Improve n lines": lines written by a lower-grade model are written again
        a += ["--redo-weak"]
    elif (getattr(job, "progress", None) or {}).get("fixes") or (getattr(job, "progress", None) or {}).get("revoice"):
        # applying fixes / re-voicing: no line's script is written again
        a += ["--keep-script"]
    if o.get("mode") == "subtitles":
        a += ["--subtitles-only"]
    return a


KNOWN = [  # (pattern in the step's output, code, message, action)
    (r"LLM_CHOICE", "llm_choice", "The best language model isn't available right now.",
     "Choose how to go on: continue with the next model, wait for the best one, or use another provider."),
    (r"LLM_NONE", "llm_key_missing", "No language model is set up.",
     "Add one in Settings → Language models (Gemini and Groq have free keys), then start the job again."),
    (r"GEMINI_API_KEY missing", "llm_key_missing", "No Gemini API key.",
     "Put GEMINI_API_KEY=... in .env (free at aistudio.google.com), then start the job again."),
    (r"'ffmpeg' not found|'ffprobe' not found", "ffmpeg_missing", "ffmpeg is not installed.",
     "Install it (macOS: `brew install ffmpeg`), then start the job again."),
    (r"Operation not permitted|PermissionError: \[Errno 1\]", "folder_denied",
     "macOS did not allow Kodama to open this video's folder.",
     "Allow it in System Settings → Privacy & Security → Files and Folders → Kodama, then start the job again."),
    (r"Video not found", "video_missing", "The video file is gone.", "Put it back, or create a new job for it."),
    (r"No dialogue lines|No subtitle", "no_subtitles", "No usable subtitles were found in this video.",
     "Add an external subtitle file next to the video (same name, .srt/.ass), then start again."),
    (r"ALREADY_ENGLISH: (.+)", "already_english", "{0}",
     "Nothing to dub. To add English subtitles made from the speech, add the video again with \"Subtitles only\"."),
    (r"ALREADY_SUBTITLED: (.+)", "already_subtitled", "{0}", "Add it with dubbing instead, or pick another video."),
    (r"Temporary failure in name resolution|nodename nor servname|Network is unreachable|getaddrinfo failed|"
     r"No route to host|Failed to establish a new connection|ConnectError|Could not resolve host", "no_internet",
     "No internet connection.", "Check the network, then start the job again."),
    (r"No space left on device|Errno 28", "disk_full", "The disk is full.", "Free some space, then start the job again."),
    (r"no provider answered.*(?:429|RESOURCE_EXHAUSTED|[Rr]ate.?limit|quota)", "llm_quota",
     "The free LLM quotas (Gemini, Groq) are used up for now.", "Start the job again later (Gemini resets daily)."),
    (r"no provider answered", "llm_unavailable", "No LLM provider answered (overloaded or out of quota).",
     "Start the job again later, or add a Groq key in .env as a fallback."),
]


def gpu_llm_keys() -> bool:
    """The GPU worker itself can only ask Gemini or Groq; with other providers the Mac answers its rewrites."""
    from ..providers.remote import env_value  # noqa: PLC0415

    return bool(env_value("GEMINI_API_KEY") or env_value("GROQ_API_KEY"))


MIN_FREE_GB = 3.0  # a dub's work files + the GPU results + the new video, with room to spare


VIDEO_MISSING = ("video_missing", "The video of this job is no longer where it was added from.",
                 "Put the video back where it was (or add it again), then press Start.")


def video_missing(j: Job) -> ErrorInfo | None:
    """Never start work (and never a GPU run) for a video that is not there (M8b safety)."""
    try:
        ok = Path(j.file).is_file()
    except (OSError, ValueError):
        ok = False
    return None if ok else ErrorInfo(*VIDEO_MISSING)


def low_disk(j: Job) -> ErrorInfo | None:
    """Fail before any work when the Mac is almost full (the work folder or the output folder)."""
    for d in (DATA_ROOT, Path(j.output_dir) if j.output_dir else None):
        while d is not None and not d.exists() and d != d.parent:
            d = d.parent
        if d is None:
            continue
        try:
            free = shutil.disk_usage(d).free / 1e9
        except OSError:
            continue
        if free < MIN_FREE_GB:
            return ErrorInfo("disk_low", f"Only {free:.1f} GB is free on this Mac; a dub needs about {MIN_FREE_GB:.0f} GB "
                                         "while it runs.", "Free some space, then start the job again.")
    return None


NAMES = {"colab": "Colab", "kaggle": "Kaggle", "manual": "the notebook", "local": "this computer", "local_nvidia": "this computer"}


def fallback_line(old: str, new: str, code: str) -> str:
    """One short line for the app; the provider's full text goes behind "Details"."""
    a, b = NAMES.get(old, old), NAMES.get(new, new)
    where = f"you run {b}" if new == "manual" else f"it runs on {b}"
    why = {"gpu_unavailable": "had no GPU free", "gpu_quota_exhausted": "has no quota left",
           "gpu_auth_missing": "is not signed in", "gpu_auth_expired": "is not signed in"}.get(
        code, "is not set up" if code.endswith("_cli_missing") else "could not run this job")
    return f"{a} {why}, so {where}."


def wrote(out: str, suffix: str) -> str | None:
    """The `output/...` path of a step's "Wrote output/<name><suffix>" line. File names may hold spaces,
    brackets, quotes or any other character, so the path runs to the suffix, not to the next space."""
    for line in out.splitlines():
        if line.startswith("Wrote output/") and (i := line.rfind(suffix)) > 0:
            return line[len("Wrote "): i + len(suffix)]
    return None


class Runner:
    def __init__(self, store: Store, meter: Meter | None = None, echo: bool = True,
                 stop: threading.Event | None = None):
        self.store, self.meter, self.echo = store, meter or Meter(store.path), echo
        self.stop = stop or threading.Event()  # set by the API server on shutdown: stop watching, keep the state
        self.staging: dict[tuple[str, int], Background] = {}  # (job, part index) -> its package being sent ahead
        self.fetching: dict[str, list[Background]] = {}  # job -> finished parts being downloaded

    # ------------------------------------------------------------------ helpers
    def say(self, msg: str) -> None:
        if self.echo:
            print(msg, flush=True)

    def move(self, job: Job, to: State, expect: State, note: str | None = None, **fields) -> Job:
        try:
            return self.store.transition(job.id, to, note, expect=expect, **fields)
        except InvalidTransition as e:
            raise Stopped(str(e)) from e

    QUOTA_CODES = {"llm_quota", "gpu_quota_exhausted"}

    # failures that are never the network's fault (the rest waits for the internet when this computer is offline)
    NOT_NETWORK = {"video_missing", "cancelled", "provider_not_implemented", "gpu_auth_missing", "internal_error",
                   "disk_low", "disk_full", "output_folder", "output_missing", "job_zip_missing"}

    def fail(self, job_id: str, err: ErrorInfo) -> Job:
        if err.code == "llm_choice" and (waiting := self.wait_for_choice(job_id, err)):
            return waiting
        if err.code in self.QUOTA_CODES and (waiting := self.wait_for_reset(job_id, err)):
            return waiting
        if (err.code == "no_internet" or err.code not in self.NOT_NETWORK and not lifecycle.online(0)) \
                and (waiting := self.wait_for(job_id, "internet", err.message)):
            return waiting
        if err.code in ("disk_low", "disk_full") and (waiting := self.wait_for(job_id, "disk", err.message)):
            return waiting
        self.say(f"FAILED: {err.message}\n  -> {err.action}")
        return self.store.transition(job_id, S.FAILED, err.code, error=err, owner_pid=None)

    def wait_for_reset(self, job_id: str, err: ErrorInfo | None, partial: bool = False) -> Job | None:
        """M7d: a quota ran out (no fallback could take the job): instead of failing, the job waits and the engine
        continues it by itself after the reset (`resume_at`, server.py `auto_resume`). Partial results stay
        watchable (a `partial` job keeps its file and goes on from there)."""
        from . import quota  # noqa: PLC0415

        j = self.store.get(job_id)
        code = err.code if err else "gpu_quota_exhausted"
        at, what = quota.resume_time(code, j.gpu_provider, self.meter)
        if not at or (not partial and not can(j.state, S.PAUSED)):
            return None
        when = quota.when(at)
        msg = f"{what[0].upper()}{what[1:]} is used up; this continues automatically after {when}."
        p = {**j.progress, "resume_at": round(at), "resume_reason": "llm" if code == "llm_quota" else "gpu",
             "notice": {"message": msg, "details": err.message if err else None}}
        self.store.update(job_id, progress=p)
        if not partial:
            j = self.store.transition(job_id, S.PAUSED, f"waiting for {what} (until {when})", owner_pid=None)
        self.store.bus.warning(job_id, "quota_wait", msg, details=err.message if err else None)
        self.say(f"WAITING: {msg}")
        return self.store.get(job_id)

    def wait_for_choice(self, job_id: str, err: ErrorInfo) -> Job | None:
        """M7e: a quality step (the dub script) found only lower-grade models. "wait": paused until the best model is
        back (`resume_at`, continued by `auto_resume`). "ask" (v1.0.4): the choice for the app (`job.llm_choice`,
        answered with POST /v1/jobs/{id}/llm-choice); nobody answering for `ask_timeout_min` = the job continues with
        the next model (`continue_at`, also by `auto_resume`; its lines are tagged and "Improve n lines" offered)."""
        from .. import llm_providers as lp  # noqa: PLC0415
        from . import quota  # noqa: PLC0415

        j = self.store.get(job_id)
        info = j.progress.get("llm_choice")
        if not info or not can(j.state, S.PAUSED):
            return None
        at = float(info.get("reset_at") or time.time() + 900)
        ask = info.get("policy", "ask") == "ask"
        why = info.get("reason_text") or "the best language model isn't available"
        go_on = ask and info.get("next")
        if go_on:  # the best model may be back sooner: whichever comes first
            info = {**info, "continue_at": round(time.time() + 60 * lp.settings()["ask_timeout_min"])}
        msg = (f"Waiting for your choice: {why}. Continues with the next model {quota.at_when(info['continue_at'])}."
               if go_on else f"Waiting for your choice: {why}. Continues by itself {quota.at_when(at)}."
               if ask else f"Waiting for the best language model: {why}. Continues by itself {quota.at_when(at)}.")
        p = {**{k: v for k, v in j.progress.items() if k != "activity"},
             "resume_at": round(min(at, info["continue_at"]) if go_on else at),
             "resume_reason": "llm_choice" if ask else "llm_best", "notice": {"message": msg, "details": None},
             "llm_choice": info}
        if not ask:
            p.pop("llm_choice", None)
        self.store.update(job_id, progress=p)
        j = self.store.transition(job_id, S.PAUSED, "waiting: the best language model", owner_pid=None)
        self.store.bus.warning(job_id, "llm_choice" if ask else "llm_best", msg)
        self.say(f"WAITING: {msg}")
        return j

    def wait_for(self, job_id: str, reason: str, details: str | None = None) -> Job | None:
        """M8c: pause the job until the internet / disk space / battery is back; the engine continues it by itself
        (`Engine.lifecycle_tick`). Remote runs go on and are re-attached on resume. None when it cannot pause."""
        j = self.store.get(job_id)
        if not can(j.state, S.PAUSED):
            return None
        msg, action = lifecycle.WORDS[reason]
        extra: dict = {}
        if reason == "disk":  # how much space it needs to go on (the limit + a margin, so it never flips back and forth)
            need = lifecycle.disk_need_gb(lifecycle.disk_free_gb(DATA_ROOT, Path(j.output_dir) if j.output_dir else None))
            msg, extra = lifecycle.disk_words(need), {"disk_need_gb": need}
        p = {**{k: v for k, v in j.progress.items() if k not in ("resume_at", "activity")},
             "resume_reason": reason, "notice": {"message": msg, "details": details}, **extra}
        self.store.update(job_id, progress=p)
        j = self.store.transition(job_id, S.PAUSED, f"waiting: {reason}", owner_pid=None)
        self.store.bus.warning(job_id, f"wait_{reason}", msg, details=details)
        self.say(f"WAITING: {msg} {action}")
        return j

    def activity(self, job_id: str, kind: str | None, part: dict | None = None, store: Store | None = None,
                 mine: dict | None = None) -> None:
        """What the job moves right now (docs/API.md `job.activity`): uploading / downloading, which part. `mine`:
        clear only that activity (a background transfer must not clear the job thread's)."""
        st = store or self.store
        cur = st.get(job_id)
        if mine is not None and not kind and cur.progress.get("activity") != mine:
            return
        p = {k: v for k, v in cur.progress.items() if k != "activity"}
        if kind:
            p["activity"] = {"kind": kind, "part": part["index"] + 1 if part and part["total"] > 1 else None,
                             "of": part["total"] if part and part["total"] > 1 else None}
        if p != cur.progress:
            st.update(job_id, progress=p)

    def in_background(self, job_id: str, kind: str, part: dict, fn, name: str) -> Background:
        """Run `fn(store)` in a thread with its own store connection, showing `kind` (uploading / downloading)."""
        def work():
            st = Store(self.store.path, persist_events=False)
            me = {"kind": kind, "part": part["index"] + 1, "of": part["total"]}
            try:
                self.activity(job_id, kind, part, store=st)
                return fn(st)
            finally:
                try:
                    self.activity(job_id, None, store=st, mine=me)
                finally:
                    st.close()
        return Background(work, name)

    def step(self, job: Job, cmd: str, args: list[str], expect: State) -> tuple[int, str]:
        """Run one engine command; stop it if the job leaves `expect` (paused / cancelled)."""
        runner = os.environ.get("KODAMA_STEP_RUNNER")
        full = [sys.executable, runner, cmd, *args] if runner else [sys.executable, "-m", f"kodama_engine.{cmd}", *args]
        log = logs_dir() / f"{job.id}.log"
        self.say(f"  {cmd} ... (log: {log})")
        with log.open("a") as f:
            f.write(f"\n===== {time.strftime('%Y-%m-%d %H:%M:%S')} {cmd} {' '.join(args)}\n")
            f.flush()
            start = f.tell()
            p = subprocess.Popen(full, stdout=f, stderr=subprocess.STDOUT, cwd=DATA_ROOT,
                                 env={**os.environ, "PYTHONUNBUFFERED": "1", "KODAMA_JOB_ID": job.id,
                                      **llm_env(job)})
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
        if m := re.search(r"^LLM_CHOICE_JSON (.+)$", out, re.M):  # M7e: what the user can choose between
            try:
                info = json.loads(m.group(1))
                self.store.update(job.id, progress={**self.store.get(job.id).progress, "llm_choice": info})
            except ValueError:
                pass
        for pat, c, msg, action in KNOWN:
            if m := re.search(pat, out):
                return ErrorInfo(c, msg.format(*(g.strip() for g in m.groups())), action)
        tail = " | ".join(l.strip() for l in out.strip().splitlines()[-3:])[-300:]
        return ErrorInfo(f"{cmd}_failed", f"{cmd} stopped with an error: {tail}",
                         f"See {logs_dir() / (job.id + '.log')}, fix the cause, then `uv run job start {job.id}`.")

    # ------------------------------------------------------------------ steps
    def run(self, job_id: str) -> Job:
        """Advance the job as far as this machine can take it right now."""
        try:
            while True:
                j = self.store.get(job_id)
                if j.state in (S.QUEUED, S.WAITING_GPU) and (gone := video_missing(j)):
                    return self.fail(j.id, gone)  # before any work, and before any GPU run
                if j.state == S.WAITING_GPU and not lifecycle.online(0):
                    return self.wait_for(j.id, "internet") or j  # nothing to upload or poll while offline
                if j.state == S.QUEUED:
                    prov = gpus.get(j.gpu_provider)
                    if isinstance(prov, gpus.NotImplementedGPU):  # say so before any work is done
                        return self.fail(j.id, prov._err())
                    if low := low_disk(j):
                        return self.wait_for(j.id, "disk", low.message) or self.fail(j.id, low)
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
        except InvalidTransition as e:  # the job moved meanwhile (paused, cancelled, stopped): never a failure
            self.say(f"Stopped: {e}")
            return self.store.get(job_id)
        except NeedInternet as e:
            return self.wait_for(job_id, "internet", str(e) or None) or self.store.get(job_id)
        except gpus.GPUProviderError as e:
            if e.err.code not in self.NOT_NETWORK and not lifecycle.online(0):
                return self.fail(job_id, e.err)  # offline: wait for the internet, no fallback to another GPU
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
        nxt = next((p for p in (gpus.ALIASES.get(x, x) for x in j.options.get("gpu_fallback") or []) if p not in tried and p in gpus.PROVIDERS), None)
        if not nxt:
            return None
        old, new = gpus.get(j.gpu_provider).label, gpus.get(nxt).label
        self.say(f"  {old}: {err.message} -> trying {new}")
        notice = {"message": fallback_line(j.gpu_provider, nxt, err.code), "details": f"{old}: {err.message} {err.action}"}
        self.store.bus.warning(j.id, "gpu_fallback", notice["message"], details=notice["details"])
        progress = {k: v for k, v in j.progress.items() if k not in ("remote", "colab_claim")}
        self.store.update(j.id, gpu_provider=nxt, progress={**progress, "gpu_tried": tried, "notice": notice})
        return nxt

    def do_prepare(self, j: Job) -> None:
        self.store.update(j.id, owner_pid=os.getpid())
        self.store.bus.progress(j.id, "preparing", message="subtitles, voice timing, dub script, speakers")
        code, out = self.step(j, "prepare", prepare_args(j), S.PREPARING)
        if code:
            self.fail(j.id, self.step_error("prepare", code, out, j))
            raise Stopped("prepare failed")
        if zp := wrote(out, "_job.zip"):
            self.store.update(j.id, clip_id=Path(zp).name[: -len("_job.zip")])
        j = self.store.get(j.id)
        src = self.source_info(j)
        if src:
            self.store.update(j.id, progress={**j.progress, "source": src})
        if j.options.get("mode") == "subtitles":  # M6b: no dub, no GPU
            mkv = self.made(j, wrote(out, "_subtitled.mkv"), "prepare")
            j = self.move(self.store.get(j.id), S.ASSEMBLING, S.PREPARING, "subtitles made", output=mkv)
            self.move(j, S.EVALUATING, S.ASSEMBLING, output=mkv)
            return
        self.move(self.store.get(j.id), S.WAITING_GPU, S.PREPARING, "prepared", owner_pid=None)

    @staticmethod
    def source_info(j: Job) -> dict | None:
        """Where the English came from (M6b, docs/API.md job `source`), from the clip's job_meta.json."""
        p = DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "job_meta.json"
        try:
            s = json.loads(p.read_text()).get("source_info") or {}
        except (OSError, json.JSONDecodeError):
            return None
        if not s.get("mode"):
            return None
        return {"mode": s["mode"], "language": s.get("language"), "note": s.get("note")}

    def do_gpu(self, j: Job) -> Job:
        zp = DATA_ROOT / "output" / f"{j.clip_id}_job.zip"
        prov = gpus.get(j.gpu_provider)
        if isinstance(prov, RemoteGPU):
            h = j.progress.get("remote")
            if h and not h.get("closed") and h.get("provider") == prov.id and "part" not in h:
                return self.do_remote(j, prov, zp)  # a run started before parts existed: follow it as it was
            return self.do_parts(j, prov, zp)
        msg = prov.submit(j, zp)
        self.store.bus.progress(j.id, "waiting_gpu", message=msg.splitlines()[0])
        self.say(msg)
        return j

    # ------------------------------------------------------------------ remote GPU (M2)
    def remote_dir(self, j: Job) -> Path:
        return DATA_ROOT / "output" / "remote" / j.id

    def set_remote(self, j: Job, h: dict) -> Job:
        keep = {k: v for k, v in h.items() if k != "new_log"}
        p = {k: v for k, v in self.store.get(j.id).progress.items() if k != "colab_claim"}
        return self.store.update(j.id, progress={**p, "remote": keep})

    def set_notice(self, j: Job, message: str | None, details: str | None = None) -> None:
        p = {k: v for k, v in self.store.get(j.id).progress.items() if k != "notice"}
        if message:
            p["notice"] = {"message": message, "details": details}
        self.store.update(j.id, progress=p)

    GPU_EST: dict[str, tuple[float | None, float | None]] = {}  # job id -> (GPU seconds, setup seconds)

    def gpu_est(self, j: Job) -> tuple[float | None, float | None]:
        if j.id not in self.GPU_EST:
            from . import preflight  # noqa: PLC0415

            try:
                est = preflight.estimate(j)
                self.GPU_EST[j.id] = (est.gpu_minutes * 60, preflight.speed_for(est.gpu, DATA_ROOT, j.gpu_provider).session_fixed_s)
            except Exception:  # noqa: BLE001 - no estimate: the defaults of core/progress.py
                self.GPU_EST[j.id] = (None, None)
        return self.GPU_EST[j.id]

    def colab_wait_s(self, j: Job) -> float | None:
        """Expected seconds until this job gets the shared Colab session (docs/API.md job.queue.wait_s)."""
        from . import progress as jobprogress  # noqa: PLC0415

        def gpu_s(x: Job) -> float | None:  # a job ahead runs on the handed-over session: no setup
            g, setup = self.gpu_est(x)
            st = jobprogress.stage_seconds(x, g, setup)
            return st[S.DUBBING]

        def remaining_s(x: Job) -> float | None:
            g, setup = self.gpu_est(x)
            e = jobprogress.overall(x, self.store.history(x.id), g, setup)
            if e.get("eta_s") is None:
                return None
            st = jobprogress.stage_seconds(x, g, setup)
            return max(0.0, e["eta_s"] - st[S.ASSEMBLING] - st[S.EVALUATING])

        return colab_share.expected_wait(self.store, j.id, gpu_s, remaining_s)

    def wait_for_colab(self, j: Job, gpu: str | None) -> str | None:
        """Colab gives one runtime at a time: wait while another job of this app holds it (first come, first
        served), then claim it. Returns a handed-over session to reuse (setup already done), None for a new one,
        or MOVED_TO_KAGGLE when the wait is long and Kaggle runs the job at the same time (kaggle_parallel)."""
        told = False
        cur = self.store.get(j.id)
        if not cur.progress.get("colab_since"):
            self.store.update(j.id, progress={**cur.progress, "colab_since": time.time()})
        while True:
            cur = self.store.get(j.id)
            if cur.state != S.WAITING_GPU or cur.gpu_provider != "colab":
                raise Stopped(f"the job was {cur.state.value} while waiting for Colab")
            with colab_share.LOCK:
                cur = self.store.update(j.id, progress={**self.store.get(j.id).progress, "colab_ping": time.time()})
                other = colab_share.holder(self.store, j.id)
                first = colab_share.first_waiting(self.store)
                if not other and first in (None, j.id) and not colab_share.warming():
                    self.store.update(j.id, progress={**{k: v for k, v in cur.progress.items()
                                                         if k not in ("notice", "colab_since", "colab_ping")},
                                                      "colab_claim": time.time()})
                    reuse, stale = colab_share.take_warm(gpu)
                    break
                wait_s = self.colab_wait_s(cur) if other else None
                long = wait_s is not None and wait_s > colab_share.PARALLEL_AFTER_S
                kaggle_ok = long and "kaggle" in gpus.PROVIDERS and gpus.get("kaggle").status().get("status") == "ready"
                if colab_share.go_parallel(cur, wait_s, kaggle_ok, self.store):
                    mins = round(wait_s / 60 / 5) * 5 or 5
                    p = {k: v for k, v in cur.progress.items() if k not in ("colab_since", "colab_ping")}
                    self.store.update(j.id, gpu_provider="kaggle", progress={
                        **p, "gpu_tried": [*(p.get("gpu_tried") or []), "colab"],
                        "notice": {"message": f"Colab is busy for about {mins} min, so this one runs on Kaggle at the same time.",
                                   "details": f"Expected wait for the shared Colab session: about {mins} min "
                                              f"(job {other.id if other else '-'} and the jobs ahead of this one). "
                                              "Settings → \"Use Kaggle in parallel when the queue is long\"."}})
                    self.say(f"  Colab wait ~{mins} min: running on Kaggle at the same time")
                    self.store.bus.warning(j.id, "gpu_parallel", f"Colab is busy for about {mins} min: running on Kaggle.")
                    return MOVED_TO_KAGGLE
            if not told and not other and colab_share.warming():
                told = True
                self.set_notice(cur, "Waiting for Colab: the GPU is being set up, this runs on it next.",
                                "A warm-up (Settings → GPU) started a Colab session; this job takes it over when "
                                "its setup is done.")
                self.store.bus.progress(j.id, "waiting_gpu", message="waiting for Colab (the GPU is being set up)")
            if not told and other:
                told = True
                self.say(f"  Colab is busy with {other.id}: waiting for it (same session afterwards)")
                self.set_notice(cur, "Waiting for Colab: another dub is using it. This one runs on the same session.",
                                f"Colab gives one GPU runtime at a time; job {other.id} is using it now. "
                                "Waiting jobs run first come, first served.")
                self.store.bus.progress(j.id, "waiting_gpu", message="waiting for Colab (another dub is using it)")
            if self.stop.wait(colab_share.WAIT_S):
                raise Stopped("the engine is shutting down while waiting for Colab")
        if stale:
            gpus.get("colab").release(j, {"session": stale})
        return reuse

    def do_parts(self, j: Job, prov: RemoteGPU, job_zip: Path) -> Job:
        """Any length (core/parts.py): the parts in order, one remote run each; a part made from unchanged content is
        never run again. Every finished part is kept; the merged results are imported at the end (partial when a run
        stopped: what is finished stays watchable, and the next start goes on with the next part)."""
        rdir = self.remote_dir(j)
        if not job_zip.exists():
            raise gpus.GPUProviderError(ErrorInfo("job_zip_missing", "The prepared video is missing.",
                                                  "Press Try again: it is prepared again."))
        bounds = parts.bounds_for(job_zip, rdir)
        n = len(bounds)
        results: list[Path | Background | None] = []
        stop = None
        for k in range(n):
            pz, rid, key = parts.package(job_zip, rdir, j.id, k)
            if (bg := self.staging.pop((j.id, k), None)) is not None:
                bg.result()  # its package went up while the previous part dubbed: `start` takes it
            if done := parts.finished(rdir, k, key):
                results.append(done)
                continue
            if n > 1:
                self.say(f"  part {k + 1} of {n} ({parts.mmss(bounds[k][0])}–{parts.mmss(bounds[k][1])})")
                cur = self.store.get(j.id)
                self.store.update(j.id, progress={**cur.progress, "part": {"index": k + 1, "total": n}})
            nxt = (lambda k=k: parts.package(job_zip, rdir, j.id, k + 1)[0]) if k + 1 < n else None
            out = self.do_remote(self.store.get(j.id), prov, pz,
                                 part={"index": k, "total": n, "rid": rid, "key": key, "next": nxt})
            if not isinstance(out, tuple):
                return out  # moved to another provider (its own run), or stopped
            _, zp, rs, why = out
            if isinstance(zp, Background):  # downloading while the next part dubs (kept by itself when it arrives)
                results.append(zp)
                continue
            if zp:
                with _PARTS_LOCK:
                    kept = parts.keep_results(rdir, k, key, zp)
                results.append(kept)
                if json.loads(zipfile.ZipFile(kept).read("results/report.json")).get("partial"):
                    stop = (rs, why)
                    break
            else:
                stop = (rs, why)
                break
        for i, r in enumerate(results):  # the parts still downloading
            if isinstance(r, Background):
                results[i] = r.result()
                if results[i] is None:  # its download failed: what comes after it waits for the next try
                    results = results[:i]
                    stop = stop or ("failed", "a finished part could not be downloaded")
                    break
        self.fetching.pop(j.id, None)
        merged = parts.merge(job_zip, rdir, results, rdir / f"{j.clip_id}_results.zip")
        if merged is None:
            rs, why = stop or ("failed", "")
            raise gpus.GPUProviderError(ErrorInfo(
                "gpu_run_lost" if rs == "lost" else "gpu_run_failed",
                f"{prov.label} stopped before any part of the dub was finished.",
                "Press Try again: it goes on from where it stopped.", f"{prov.label}: {rs} {why}".strip()))
        if stop:
            self.store.bus.warning(j.id, "remote_partial", f"{prov.label} stopped; what is finished can be watched",
                                   details=f"{stop[0]} {stop[1]}".strip())
        return self.import_results(j.id, merged)

    def do_remote(self, j: Job, prov: RemoteGPU, job_zip: Path, part: dict | None = None):
        """Start (or re-attach to) the remote run, follow it, import its results by itself. With `part`
        (do_parts) the run is one part: the remote GPU sees only its id, and the results are returned
        ("part", results zip | None, remote state, why) instead of imported."""
        rid = part["rid"] if part else None
        me = (lambda x: dataclasses.replace(x, clip_id=rid)) if rid else (lambda x: x)
        h = j.progress.get("remote")
        rdir = self.remote_dir(j)
        multi = bool(part and part["total"] > 1)
        cache = rdir / (f"progress_cache_p{part['index'] + 1:02d}.tgz" if multi else "progress_cache.tgz")
        if part and h and not h.get("closed") and h.get("part") != part["index"]:
            h = None  # the handle of another part: this part starts its own run
        if not h or h.get("provider") != prov.id or h.get("closed"):
            if not job_zip.exists():
                raise gpus.GPUProviderError(ErrorInfo("job_zip_missing", f"The job zip {job_zip.name} is missing.",
                                                      f"Prepare the job again: `uv run job start {j.id}`."))
            reuse = None
            gflag = GPU_FLAG.get(j.options.get("gpu_type") or "Tesla T4", "T4")
            if prov.id == "colab" and part and part["index"] > 0 and j.state == S.DUBBING:
                reuse, stale = colab_share.take_warm(gflag)  # the session the previous part handed over
                if stale:
                    prov.release(j, {"session": stale})
            elif prov.id == "colab":
                reuse = self.wait_for_colab(j, gflag)
                if reuse == MOVED_TO_KAGGLE:
                    return self.do_gpu(self.store.get(j.id))
                j = self.store.get(j.id)
                if (j.progress.get("notice") or {}).get("message", "").startswith("Waiting for Colab"):
                    self.set_notice(j, None)
            self.say(f"  {prov.label}: starting" + (" (resuming from the saved progress cache)" if cache.exists() else "")
                     + (f" on the session {reuse} (already set up)" if reuse else ""))
            self.store.bus.progress(j.id, "waiting_gpu", message=f"{prov.label}: " + ("reusing the session" if reuse else "allocating a GPU"))
            self.activity(j.id, "uploading", part)
            try:
                h = prov.start(me(j), job_zip, cache if cache.exists() else None, reuse=reuse) if reuse else \
                    prov.start(me(j), job_zip, cache if cache.exists() else None)
            finally:
                self.activity(j.id, None)
            h["attempt"] = (j.progress.get("remote") or {}).get("attempt", 0) + 1
            h["job_zip"] = str(job_zip)
            if part:
                h.update(part=part["index"], parts=part["total"], rid=rid, part_key=part["key"])
            j = self.set_remote(j, h)
            self.say(f"  {prov.label}: started ({h.get('session') or h.get('kernel')})")
        else:
            self.say(f"  {prov.label}: re-attaching to {h.get('session') or h.get('kernel')}")
        log = logs_dir() / f"{j.id}.log"
        last = None
        while True:
            cur = self.store.get(j.id)
            if cur.gpu_provider != prov.id and cur.state == S.WAITING_GPU:  # moved (POST /move): leave this queue
                prov.release(cur, h)
                self.set_remote(cur, {**h, "closed": True, "moved_to": cur.gpu_provider})
                self.say(f"  moved from {prov.label} to {cur.gpu_provider}")
                p = {k: v for k, v in self.store.get(j.id).progress.items() if k != "remote"}
                self.store.update(j.id, progress={**p, "gpu_tried": [*(p.get("gpu_tried") or []), prov.id]})
                return self.do_gpu(self.store.get(j.id))
            if cur.state not in (S.WAITING_GPU, S.DUBBING):
                if cur.state == S.FAILED:  # cancelled: stop paying for the GPU
                    prov.release(me(cur), h)
                    self.set_remote(cur, {**h, "closed": True})
                    raise Stopped("cancelled: the remote GPU was released")
                raise Stopped(f"the job was {cur.state.value}; the remote run goes on (`uv run job resume {j.id}` re-attaches)")
            if not lifecycle.online():  # M8c: the GPU keeps working; nothing is counted as lost while offline
                if (cur.progress.get("notice") or {}).get("message") != OFFLINE_NOTICE:
                    self.set_notice(cur, OFFLINE_NOTICE)
                    self.store.bus.warning(j.id, "wait_internet", OFFLINE_NOTICE)
                if self.stop.wait(min(prov.poll_s, 10.0) or 0.01):
                    raise Stopped("the engine is shutting down; the remote run goes on")
                continue
            if (cur.progress.get("notice") or {}).get("message") == OFFLINE_NOTICE:
                self.set_notice(cur, None)  # online again: the warning ends too (the app shows nothing for it)
                self.store.bus.resumed(j.id, "internet", f"{Path(j.file).stem}: continues now (the internet is back).")
            fails = h.get("poll_failures", 0)
            h = prov.poll(me(cur), h)
            if h.get("poll_failures", 0) > fails and not lifecycle.online(0):
                h["poll_failures"], h["remote_state"] = fails, (cur.progress.get("remote") or {}).get("remote_state", "")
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
            if rs == "dubbing" and multi and part.get("next") and hasattr(prov, "stage") and h.get("session") \
                    and (j.id, part["index"] + 1) not in self.staging:
                nk, sess, mk = part["index"] + 1, h["session"], part["next"]
                self.staging[(j.id, nk)] = self.in_background(
                    j.id, "uploading", {"index": nk, "total": part["total"]},
                    lambda st: prov.stage(sess, mk()), f"stage-{j.id}-{nk}")
            now = (rs, h.get("chunk"), h.get("chunks"))
            if now != last:
                last = now
                stage = "dubbing" if cur.state == S.DUBBING else "waiting_gpu"
                of = f" (part {part['index'] + 1} of {part['total']})" if multi else ""
                self.store.bus.progress(j.id, stage, h.get("chunk") if h.get("chunks") else None, h.get("chunks"),
                                        message=f"{prov.label}: {rs}{of}")
            # Colab: keep a copy of the progress cache after every finished chunk (a lost VM resumes from it)
            if prov.id == "colab" and h.get("chunk") and h["chunk"] > h.get("cache_chunk", 0) and rs == "dubbing":
                if prov.save_cache(me(cur), h, cache):
                    h["cache_chunk"] = h["chunk"]
            self.set_remote(cur, h)
            if rs == "done" or rs == "finished" or rs.startswith("failed") or rs == "lost":
                return self.remote_finished(self.store.get(j.id), prov, h, cache, part)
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

    def remote_finished(self, j: Job, prov: RemoteGPU, h: dict, cache: Path, part: dict | None = None):
        if part:
            j = dataclasses.replace(j, clip_id=part["rid"])
        tag = f"p{part['index'] + 1:02d}_" if part and part["total"] > 1 else ""
        rdir = self.remote_dir(j) / f"{tag}run{h.get('attempt', 1)}"
        rs = h.get("remote_state", "")
        more = bool(part and part["index"] + 1 < part["total"] and rs == "done")
        if more and hasattr(prov, "park") and h.get("session") and not h.get("second_pass") \
                and (parked := prov.park(j, h)):
            return self.part_in_background(j, prov, h, parked, rdir, cache, part)
        self.activity(j.id, "downloading", part)
        try:
            zp = prov.fetch(j, h, rdir) if h.get("remote_state") != "lost" else None
        finally:
            self.activity(j.id, None)
        rs = h.get("remote_state", "")  # Kaggle reads it from the run's outputs
        if zp is None and rs != "lost" and not lifecycle.online(0):  # keep the run: fetched again after the wait
            raise NeedInternet(f"{prov.label}: the results could not be downloaded (offline)")
        report = None
        if zp:
            try:
                report = gpus.read_results(zp, j.clip_id)
            except gpus.GPUProviderError:
                zp = None
        more = bool(part and part["index"] + 1 < part["total"] and rs == "done")
        wanted = bool(report and not report.get("partial") and report.get("rewrite_requests")
                      and not (prov.keys_on_gpu and gpu_llm_keys()) and not h.get("second_pass"))
        # keep the cache: for a resume, the second pass, or (Colab) a later re-dub of a few lines
        if rs != "lost" and (rs != "done" or wanted or prov.id == "colab"):
            self.store.bus.progress(j.id, j.state.value, message=f"{prov.label}: keeping the GPU work for later fixes")
            t0 = time.time()
            kept = prov.save_cache(j, h, cache)
            self.say(f"  progress cache {'saved' if kept else 'not saved (a re-dub starts that work again)'} "
                     f"in {time.time() - t0:.0f}s")
        if rs != "lost":
            keep_min = colab_share.settings()["keep_after_min"] if prov.id == "colab" else 0
            if more and prov.id == "colab" and h.get("session"):  # the next part of this job takes the set-up session
                colab_share.put_warm(h["session"], h.get("gpu"), keep_s=900)
                self.say(f"  keeping the Colab session {h['session']} for the next part")
            elif prov.id == "colab" and colab_share.waiting(self.store, j.id) and h.get("session"):
                colab_share.put_warm(h["session"], h.get("gpu"))  # the next Colab job takes it over (setup done)
                self.say(f"  keeping the Colab session {h['session']} for the next job")
            elif keep_min and h.get("session"):  # Settings: keep the GPU ~10 min for a re-dub / the next job
                colab_share.put_warm(h["session"], h.get("gpu"), keep_s=keep_min * 60)
                self.say(f"  keeping the Colab session {h['session']} for {keep_min} min (Settings)")
            else:
                for bg in self.fetching.get(j.id, []):
                    bg.result()  # finished parts still downloading from this session: before it is stopped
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
                shutil.copy2(h.get("job_zip") or DATA_ROOT / "output" / f"{j.clip_id}_job.zip", job_zip)
                with zipfile.ZipFile(job_zip, "a") as z:
                    z.writestr("job/rewrite_candidates.json", json.dumps(cands, ensure_ascii=False, indent=1))
                self.store.bus.progress(j.id, j.state.value, message="second GPU pass: regenerating rewritten lines")
                self.say("  second GPU pass: only the rewritten lines are generated again")
                h2 = prov.start(j, job_zip, cache if cache.exists() else None)
                h2.update(attempt=h.get("attempt", 1) + 1, second_pass=True, first_results=str(zp), job_zip=str(job_zip))
                if part:
                    h2.update(part=part["index"], parts=part["total"], rid=part["rid"], part_key=part["key"])
                self.set_remote(j, h2)
                return self.do_remote(self.store.get(j.id), prov, job_zip, part)
        if not zp and h.get("second_pass") and h.get("first_results"):
            zp = Path(h["first_results"])  # the second pass failed: the first one is still a full dub
            self.store.bus.warning(j.id, "second_pass_failed", "The rewrite pass failed; using the first results.")
        if part:
            return ("part", zp, rs, h.get("lost_reason") or "")
        if zp:
            if rs != "done":
                self.store.bus.warning(j.id, "remote_partial", f"{prov.label}: the run stopped ({rs}); importing what is finished")
            return self.import_results(j.id, zp)
        if rs == "lost" or rs.startswith("failed"):
            why = h.get("lost_reason") or rs
            raise gpus.GPUProviderError(ErrorInfo(
                "gpu_run_lost" if rs == "lost" else "gpu_run_failed",
                f"{prov.label} stopped before any part of the dub was finished.",
                "Press Try again: it goes on from where it stopped.", f"{prov.label}: {rs} ({why})"))
        raise gpus.GPUProviderError(ErrorInfo("results_missing", f"{prov.label} finished, but no results came back.",
                                              "Press Try again.", f"{prov.label}: {rs}"))

    def part_in_background(self, j: Job, prov: RemoteGPU, h: dict, parked: dict, rdir: Path, cache: Path,
                           part: dict):
        """M8c: a finished part (not the last) of a Colab job: its results were moved aside on the GPU; the session
        goes straight to the next part and they are downloaded meanwhile, then kept (`parts.keep_results`)."""
        jid = j.id  # j.clip_id is the part's remote id here
        colab_share.put_warm(h["session"], h.get("gpu"), keep_s=900)
        self.say(f"  keeping the Colab session {h['session']} for the next part; part {part['index'] + 1} downloads meanwhile")
        measured = None
        if h.get("units_before") is not None and (after := prov.balance()):
            if (m := round(h["units_before"] - after["units"], 3)) > 0:
                self.meter.record_units(prov.id, m, jid, f"measured:{h.get('session')}:{h.get('attempt')}")
                measured = m
        self.set_remote(j, {**h, "closed": True, "parked": parked, "units_measured": measured is not None})
        k, key, jj, hh = part["index"], part["key"], j, dict(h)
        jdir = self.remote_dir(j)  # the job's parts state (rdir is this run's download folder)

        def fetch(st: Store) -> Path | None:
            zp = prov.fetch_parked(jj, hh, parked, rdir, cache)
            if not zp:
                return None
            try:
                report = gpus.read_results(zp, jj.clip_id)
            except gpus.GPUProviderError:
                return None
            if hh.get("started"):  # GPU time outside the worker's own report (setup, packing)
                wall_h = max(0.0, time.time() - (hh.get("running_since") or hh["started"])) / 3600
                worker_h = sum(float(s.get("minutes") or 0) for s in report.get("sessions", [])[-1:]) / 60
                if (extra := wall_h - worker_h) > 0.01:
                    Meter(st.path).record_gpu(prov.id, extra, report.get("gpu"), jid,
                                              f"remote-overhead:{hh.get('session')}:{hh.get('attempt')}",
                                              units=measured is None)
            with _PARTS_LOCK:
                return parts.keep_results(jdir, k, key, zp)

        bg = self.in_background(jid, "downloading", part, fetch, f"fetch-{jid}-{k}")
        self.fetching.setdefault(jid, []).append(bg)
        return ("part", bg, "done", "")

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
        for k in ("remote", "plan", "redub_lines", "gpu_tried", "notice", "source", "improve", "fixes", "previous_output",
                  "revoice"):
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
        made = wrote(out, ".mkv")
        mkv = self.made(j, made, "assemble")
        if "_partial" in Path(made or "").name or j.progress.get("chunk", 0) < (j.progress.get("chunks") or 0):
            self.move(j, S.PARTIAL, S.ASSEMBLING, "partial dub", output=mkv, owner_pid=None)
            self.store.bus.finished(j.id, mkv, partial=True)
            self.say(f"Partial dub (up to {j.progress.get('dub_end') or 0:.0f} s): {mkv}")
            left = self.meter.gpu_left_hours(j.gpu_provider)
            if left is not None and left < 0.05:  # the GPU quota ended the run: go on after its reset
                self.wait_for_reset(j.id, None, partial=True)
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
            if given := voicelib.remember_borrowed(DATA_ROOT / "work" / "clips" / (j.clip_id or "-"), name):
                self.say(f"Voice library ({name}): matching voices kept for " + ", ".join(given))
        except Exception as e:  # noqa: BLE001 - the dub is done either way
            self.say(f"  (voice library not updated: {e})")

    def made(self, j: Job, rel: str | None, step: str) -> str:
        """The MKV a step wrote, delivered to the job's output folder. A job never goes on without its file."""
        src = DATA_ROOT / rel if rel else None
        if not src or not src.is_file():
            self.fail(j.id, ErrorInfo("output_missing", f"{step} finished but the dubbed video was not found.",
                                      "Press Try again; it uses the GPU results that are already there."))
            raise Stopped("no output file")
        try:
            return self.deliver(j, src) if j.output_dir else str(src)
        except OSError as e:
            self.fail(j.id, ErrorInfo("output_folder", f"The dubbed video could not be saved in {j.output_dir}: {e.strerror or e}.",
                                      "Choose another folder for dubbed videos in Settings, then press Try again."))
            raise Stopped("output folder") from e

    def heal_delivery(self, j: Job) -> str | None:
        """A finished job without its file (e.g. M7d: a file name with spaces was not read): deliver the MKV
        that `assemble` already wrote. No GPU, nothing re-made. Returns the new output path."""
        if j.state != S.DONE or (j.output and Path(j.output).is_file()) or not j.clip_id:
            return None
        suffix = "_subtitled.mkv" if j.options.get("mode") == "subtitles" else "_dubbed.mkv"
        src = DATA_ROOT / "output" / f"{j.clip_id}{suffix}"
        if not src.is_file():
            return None
        out = self.deliver(j, src) if j.output_dir else str(src)
        self.store.update(j.id, output=out)
        self.say(f"Delivered the finished dub: {out}")
        return out

    def deliver(self, j: Job, mkv: Path) -> str:
        """Copy to the job's output folder as '<name> [EN dub].mkv' (PRODUCT_SPEC §5.2)."""
        d = Path(j.output_dir)
        d.mkdir(parents=True, exist_ok=True)
        tag = "EN subs" if j.options.get("mode") == "subtitles" else "EN dub"
        dest = d / f"{Path(j.file).stem} [{tag}]{' (partial)' if '_partial' in mkv.name else ''}.mkv"
        tmp = dest.with_name(f".{dest.name}.part")
        shutil.copy2(mkv, tmp)
        tmp.replace(dest)  # a new file, not rewritten in place: a player that has the old one open keeps working
        return str(dest)

    def do_evaluate(self, j: Job) -> None:
        self.store.update(j.id, owner_pid=os.getpid())
        subs_only = j.options.get("mode") == "subtitles"
        if j.options.get("evaluate", True) and j.output and not subs_only:
            self.store.bus.progress(j.id, "evaluating")
            src = DATA_ROOT / "output" / f"{j.clip_id}_dubbed.mkv"
            out_dir = DATA_ROOT / "work" / "clips" / (j.clip_id or "-") / "eval"  # per clip: the review reads it
            code, out = self.step(j, "evaluate", [str(src if src.exists() else j.output), "--out", str(out_dir)],
                                  S.EVALUATING)
            if code:  # the dub itself is fine: a failed evaluation is a warning, not a failed job
                self.store.bus.warning(j.id, "evaluate_failed", self.step_error("evaluate", code, out, j).message)
        out = self.store.get(j.id).output
        if not out or not Path(out).is_file():  # "Done" only with the file there
            self.fail(j.id, ErrorInfo("output_missing", "The dubbed video was not found after the last step.",
                                      "Press Try again; it uses the GPU results that are already there."))
            raise Stopped("no output file")
        self.move(self.store.get(j.id), S.DONE, S.EVALUATING, owner_pid=None)
        if not subs_only:
            self.record_timings(self.store.get(j.id))
            self.add_to_library(self.store.get(j.id))
        self.store.bus.finished(j.id, j.output)
        self.say(f"Done: {j.output}")

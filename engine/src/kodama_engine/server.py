"""The engine's local API (milestone M3, docs/API.md): HTTP + one WebSocket on 127.0.0.1.

    uv run engine serve [--port 0]

Prints one JSON line {"api": "v1", "port", "token", "pid", "url"} and writes the same object to
<app-data>/engine.json (owner-only), so the app can find the engine. Every request needs
`Authorization: Bearer <token>`; the token is new for every start.

Jobs run in background threads, each with its own job-store connection, through the same
Runner as `uv run job`. Events of those jobs (the in-process BUS) go to every WebSocket client.
On shutdown (Ctrl-C, SIGTERM or POST /v1/shutdown): local steps are stopped and their jobs
paused (resume redoes the step); remote GPU runs go on and are re-attached on the next start.
"""

from __future__ import annotations

import asyncio
import hmac
import json
import sys
import re
import logging
import os
import secrets
import signal
import subprocess
import threading
import time
from pathlib import Path

from aiohttp import WSMsgType, web

from .core import colab_account, quickfix
from .core import versions as lineversions
from .core import keys as appkeys
from .core import colab_share, gpu_cache, lifecycle, local_gpu, preflight, review, service, storage, voicelib
from .core import series as seriesmod
from .core import progress as jobprogress
from .core import setup as provsetup
from .core.appdata import app_dir, logs_dir
from .core.events import BUS, ErrorInfo, Event, public_error
from .core.runner import Runner
from .core.states import InvalidTransition, State
from .core.store import WAIT_KEYS, Store
from .core import follow
from .core.usage import Meter
from .paths import DATA_ROOT
from .providers import gpu as gpus

API = "v1"
ENGINE = web.AppKey("engine", object)
CLEANUP = web.AppKey("cleanup", asyncio.Task)
WATCH = web.AppKey("watch", asyncio.Task)
WATCH_S = 10.0  # M8c lifecycle tick
S = State
log = logging.getLogger("kodama_engine.server")


def err(status: int, code: str, message: str, action: str) -> web.Response:
    return web.json_response({"error": public_error({"code": code, "message": message, "action": action})}, status=status)


class Engine:
    def __init__(self, token: str):
        self.token = token
        self.store = Store()  # the loop thread's connection; it also saves every event
        self.stop = threading.Event()
        self.threads: dict[str, threading.Thread] = {}
        self.clients: set[asyncio.Queue] = set()
        self.sockets: set[web.WebSocketResponse] = set()
        self.loop: asyncio.AbstractEventLoop | None = None
        self._est: dict[str, tuple[bool, float | None, float | None]] = {}  # job -> (prepared, gpu s, setup s)
        self._est_busy: set[str] = set()
        self._unsub = BUS.subscribe(self._fan_out)
        self.awake = lifecycle.AWAKE()  # M8c: no idle sleep while a job works
        self.clock = lifecycle.WakeClock()

    # ------------------------------------------------------------------ events -> WebSocket clients
    def _fan_out(self, ev: Event) -> None:
        if self.loop is None or self.loop.is_closed():
            return
        d = public_event(ev.to_dict())
        for q in list(self.clients):
            self.loop.call_soon_threadsafe(q.put_nowait, d)

    # ------------------------------------------------------------------ progress estimate (job.eta)
    def eta(self, j) -> dict:
        prepared = bool(j.clip_id) and (DATA_ROOT / "work" / "clips" / j.clip_id / "job" / "lines.json").exists()
        have = self._est.get(j.id)
        if (have is None or have[0] != prepared) and j.id not in self._est_busy and j.state not in (S.DONE,):
            self._est_busy.add(j.id)

            def work(job=j, prep=prepared) -> None:  # the pre-flight reads reports: off the request path
                try:
                    est = preflight.estimate(job)
                    sp = preflight.speed_for(est.gpu, DATA_ROOT, job.gpu_provider)
                    self._est[job.id] = (prep, est.gpu_minutes * 60, sp.session_fixed_s)
                except Exception:  # noqa: BLE001 - no estimate: the defaults in core/progress.py
                    self._est[job.id] = (prep, None, None)
                finally:
                    self._est_busy.discard(job.id)

            threading.Thread(target=work, daemon=True).start()
        _, gpu_s, setup_s = have or (prepared, None, None)
        try:
            return jobprogress.overall(j, self.store.history(j.id), gpu_s, setup_s)
        except Exception:  # noqa: BLE001
            log.exception("eta %s", j.id)
            return {"percent": None, "eta_s": None, "stage": j.state.value}

    # ------------------------------------------------------------------ job threads
    def running(self, jid: str) -> bool:
        t = self.threads.get(jid)
        return bool(t and t.is_alive())

    def run_job(self, jid: str, results: Path | None = None) -> None:
        """Run the job in its own thread. `results`: a manual job's results zip to import first (then it goes on)."""
        prev = self.threads.get(jid)

        def work() -> None:
            if prev and prev.is_alive():
                prev.join()  # e.g. resume right after pause: the old thread is still stopping
            st = Store(persist_events=False)
            try:
                r = Runner(st, echo=False, stop=self.stop)
                r.import_results(jid, results) if results else r.run(jid)
                self.next_batch(st, jid)
            except Exception as e:  # noqa: BLE001 - a bug must fail the job visibly, not kill the engine
                log.exception("job %s", jid)
                try:
                    cur = st.get(jid)
                    if self.stop.is_set() and cur.state not in (S.DONE, S.FAILED, S.PAUSED):
                        st.transition(jid, S.PAUSED, "engine stopped", owner_pid=None)  # quit / restart: Resume goes on
                    elif cur.state not in (S.PAUSED, S.DONE, S.FAILED):  # a paused job is never failed by a bug
                        st.transition(jid, S.FAILED, "internal error", error=ErrorInfo(
                            "internal_error", "Something went wrong in the engine.",
                            "Press Try again; it continues from the last finished step.",
                            details=f"{type(e).__name__}: {str(e)[:300]}"), owner_pid=None)
                        self.next_batch(st, jid)  # a re-dub of fixes goes back to the finished dub
                except Exception:  # noqa: BLE001
                    log.exception("job %s: could not record the error", jid)
            finally:
                st.close()

        t = threading.Thread(target=work, name=f"job-{jid}", daemon=True)
        self.threads[jid] = t
        t.start()

    def next_batch(self, st: Store, jid: str) -> bool:
        """After a re-dub of fixes ended. Finished: its fixes leave "running"; when the next batch was queued ("Apply
        when this finishes") the saved fixes are applied and that re-dub starts. Failed or cancelled: the job goes back
        to the finished dub (Done, Watch & review, `redub_stopped` "Re-dub of 6 fixes stopped · Resume") and its fixes
        wait again. Also called every minute (a restart in between). Returns True when a batch started."""
        j = st.get(jid)
        if self.running_other(jid) or j.state not in (S.DONE, S.PARTIAL, S.FAILED):
            return False
        if j.state == S.FAILED and j.progress.get("fixes"):
            self.redub_stopped(st, j)
            return False
        d = st.review(jid)
        if not d.get("running") and not d.get("queued"):
            return False
        q = d.get("queued")
        d = {k: v for k, v in d.items() if k not in ("running", "queued")}
        st.put_review(jid, d)
        if not q:
            return False
        return self.apply_saved(st, st.get(jid), q.get("line_ids", []))

    def apply_saved(self, st: Store, j, extra_ids: list[int]) -> bool:
        """The saved fixes and name spellings applied by the engine, then one re-dub of them (+ `extra_ids`)."""
        d = st.review(j.id)
        fixes, names = d.get("fixes") or {}, d.get("names") or {}
        ids = sorted({*extra_ids, *(int(k) for k in fixes)})
        try:
            if fixes:
                service.patch_lines(j, [{"id": int(k), **{f: v for f, v in fx.items() if f != "suggested"}}
                                        for k, fx in fixes.items()])
            if names:
                review.set_names(j, service.lines(j)["lines"], [{"name": n, "say": s} for n, s in names.items()])
        except Exception:  # noqa: BLE001 - a fix the engine refuses now: they stay saved for the user's own Apply
            log.exception("saved fixes %s", j.id)
            return False
        if not ids:
            return False
        service.applied_review_work(st, j.id, ids)
        start_redub_sync(self, st, st.get(j.id), ids, {"fixes": True})
        st.bus.resumed(j.id, "fixes", f"{Path(j.file).stem}: re-dubbing {len(ids)} fix(es).")
        return True

    def redub_stopped(self, st: Store, j) -> None:
        """A re-dub of fixes failed or was cancelled: never hide the finished dub. Back to Done with the last video;
        the fixes it was applying wait again (merged under any newer ones); Resume starts them again."""
        prev = j.progress.get("previous_output")
        d = st.review(j.id)
        run = d.get("running") or {}
        n = len(run.get("fixes") or {}) + len(run.get("names") or {}) or len(j.progress.get("redub_lines") or [])
        err = j.error or {}
        stopped = {"fixes": n, "line_ids": sorted({*(run.get("line_ids") or []), *(j.progress.get("redub_lines") or [])}),
                   "cancelled": err.get("code") == "cancelled",
                   **({"error": err} if err and err.get("code") != "cancelled" else {})}
        if prev and Path(prev).exists():  # else no finished dub to go back to: it stays failed (Try again)
            keep = {k: v for k, v in j.progress.items() if k in ("source",)}
            st.transition(j.id, S.DONE, "re-dub stopped: back to the finished dub", output=prev,
                          progress={**keep, "redub_stopped": stopped}, owner_pid=None)
        d = {k: v for k, v in d.items() if k not in ("running", "queued")}
        d["fixes"] = {**(run.get("fixes") or {}), **(d.get("fixes") or {})}
        d["names"] = {**(run.get("names") or {}), **(d.get("names") or {})}
        st.put_review(j.id, {k: v for k, v in d.items() if v})

    def running_other(self, jid: str) -> bool:
        t = self.threads.get(jid)
        return bool(t and t.is_alive() and t is not threading.current_thread())

    def auto_resume(self, now: float | None = None) -> list[str]:
        """M7d: continue every job whose quota has reset (`progress.resume_at` passed). Returns their ids."""
        now = time.time() if now is None else now
        done = []
        st = Store(persist_events=False)  # called from the cleanup loop's worker thread: its own connection
        try:
            self._auto_resume(st, now, done)
            for j in st.list({S.DONE, S.PARTIAL, S.FAILED}):  # a queued batch after a restart
                try:
                    if self.next_batch(st, j.id):
                        done.append(j.id)
                except Exception:  # noqa: BLE001
                    log.exception("next batch %s", j.id)
        finally:
            st.close()
        return done

    def _auto_resume(self, st: Store, now: float, done: list[str]) -> None:
        for j in st.list({S.PAUSED, S.PARTIAL}):
            at = j.progress.get("resume_at")
            if not at or at > now or self.running(j.id):
                continue
            reason = j.progress.get("resume_reason") or "gpu"
            choice = j.progress.get("llm_choice") or {}
            # v1.0.4: nobody chose in time and the best model is not back yet → the next model writes it
            timed_out = reason == "llm_choice" and choice.get("continue_at") and (choice.get("reset_at") or 0) > now
            p = {k: v for k, v in j.progress.items() if k not in ("resume_at", "resume_reason", "notice", "llm_choice")}
            st.update(j.id, progress=p, **({"options": {**j.options, "llm_policy": "continue"}} if timed_out else {}))
            try:
                if j.state == S.PAUSED:
                    st.resume(j.id)
                else:  # partial: the watchable part stays; the GPU goes on from where it stopped
                    st.transition(j.id, S.WAITING_GPU, "quota reset: continuing")
            except Exception:  # noqa: BLE001 - e.g. the user cancelled meanwhile
                log.exception("auto resume %s", j.id)
                continue
            if timed_out:
                st.bus.resumed(j.id, "llm_choice_timeout", f"{Path(j.file).stem}: nobody chose, so it continues with "
                               "the next language model. You can improve those lines later.")
            elif reason in ("llm_choice", "llm_best"):
                st.bus.resumed(j.id, reason, f"{Path(j.file).stem}: continues now (the best language model is back).")
            else:
                what = "the language model's daily limit" if reason == "llm" else "the GPU quota"
                st.bus.resumed(j.id, reason, f"{Path(j.file).stem}: continues now ({what} has reset).")
            self.run_job(j.id)
            done.append(j.id)

    def auto_name_speakers(self, now: float | None = None) -> list[str]:
        """After Gemini's daily reset: a finished job whose speakers could not be named for lack of quota (its
        speaker warning has `retry_at`) is prepared again on this Mac (no GPU; everything but the speaker names is
        cached). Lines whose voice changes then show as pending fixes, so only they are re-dubbed when the user
        applies them (GET /lines `speakers.named_again`). Once per job. Returns the ids started."""
        now = time.time() if now is None else now
        started: list[str] = []
        main = Store(persist_events=False)  # called from the cleanup loop's worker thread: its own connection
        try:
            self._auto_name(main, now, started)
        finally:
            main.close()
        return started

    def _auto_name(self, main: Store, now: float, started: list[str]) -> None:
        for j in main.list({S.DONE}):
            w = (service.prepared_speakers(j) or {}).get("warning") or {}
            at = w.get("retry_at")
            if not at or at > now or j.progress.get("speakers_retry") or self.running(j.id):
                continue
            main.update(j.id, progress={**j.progress, "speakers_retry": now})
            started.append(j.id)

            def work(jid: str = j.id) -> None:
                st = Store(persist_events=False)
                try:
                    from .core.runner import prepare_args  # noqa: PLC0415

                    job = st.get(jid)
                    code, _ = Runner(st, echo=False, stop=self.stop).step(
                        job, "prepare", prepare_args(job) + ["--redo-weak"], S.DONE)
                    job = st.get(jid)
                    sp = service.prepared_speakers(job) or {}
                    changed = service.speaker_changes(job) if not code else []
                    ok = not code and not (sp.get("warning") or {}).get("retry_at")
                    st.update(jid, progress={**job.progress, "speakers_named": {
                        "at": round(time.time(), 0), "ok": ok, "changed": changed}})
                    if ok:
                        st.bus.warning(jid, "speakers_named",
                                       f"{Path(job.file).stem}: speakers named; {len(changed)} line(s) get another voice."
                                       if changed else f"{Path(job.file).stem}: speakers named; no voice changes.")
                except Exception:  # noqa: BLE001 - the job stays as it was; the warning stays
                    log.exception("name speakers %s", jid)
                finally:
                    st.close()

            t = threading.Thread(target=work, name=f"speakers-{j.id}", daemon=True)
            self.threads[j.id] = t
            t.start()

    def prepare_again(self, jid: str) -> None:
        """A dub whose cache was cleared: prepare it again (no GPU) so Watch & review and Fix work again."""
        if self.running(jid):
            return

        def work() -> None:
            st = Store(persist_events=False)
            try:
                from .core.runner import prepare_args  # noqa: PLC0415

                job = st.get(jid)
                st.bus.progress(jid, job.state.value, message="Preparing the dub again for Fix")
                code, _ = Runner(st, echo=False, stop=self.stop).step(job, "prepare", prepare_args(job), job.state)
                job = st.get(jid)
                st.update(jid, progress={**job.progress, "prepared_again": {"at": round(time.time()), "ok": not code}})
                st.bus.progress(jid, job.state.value, message="Ready for Fix" if not code else "Could not prepare it again")
            except Exception:  # noqa: BLE001 - the job stays as it was
                log.exception("prepare again %s", jid)
            finally:
                st.close()

        t = threading.Thread(target=work, name=f"prepare-{jid}", daemon=True)
        self.threads[jid] = t
        t.start()

    def heal_outputs(self) -> list[str]:
        """On start: a finished job without its file gets the MKV assemble already wrote (Runner.heal_delivery)."""
        out = []
        for j in self.store.list({S.DONE}):
            try:
                if f := Runner(self.store, echo=False).heal_delivery(j):
                    log.info("job %s: delivered %s", j.id, f)
                    out.append(j.id)
            except Exception:  # noqa: BLE001 - the job stays as it was; the app shows the missing file
                log.exception("deliver %s", j.id)
        return out

    def reattach_remote(self) -> list[str]:
        """After a restart: follow remote GPU runs that went on while the engine was down."""
        from .providers.remote import REMOTE  # noqa: PLC0415

        out = []
        for j in self.store.list({S.WAITING_GPU, S.DUBBING}):
            h = j.progress.get("remote")
            if h and not h.get("closed") and j.gpu_provider in REMOTE and not self.running(j.id):
                self.run_job(j.id)
                out.append(j.id)
        return out

    # ------------------------------------------------------------------ M8c: lifecycle and resilience
    WORKING = {S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING}
    WAITS = ("internet", "disk", "battery")

    def lifecycle_tick(self, interval: float = 10.0) -> dict:
        """Every few seconds (`on_startup`): keep-awake, wake, internet / disk / battery waits. Returns what it did."""
        st = Store(persist_events=False)
        try:
            return self._tick(st, interval)
        finally:
            st.close()

    def _tick(self, st: Store, interval: float) -> dict:
        did: dict = {"woke_s": 0.0, "resumed": [], "paused": []}
        jobs = st.list()
        working = [j for j in jobs if j.state in self.WORKING]
        self.awake.hold() if working else self.awake.release()
        if gap := self.clock.slept(interval):  # the computer slept: follow the remote runs again, collect, go on
            did["woke_s"] = round(gap)
            lifecycle.forget_online()
            log.info("woke up after %.0f s asleep", gap)
            self.reattach_remote()
        cfg = lifecycle.settings()
        waiting = [j for j in jobs if j.state == S.PAUSED and j.progress.get("resume_reason") in self.WAITS]
        reasons = {j.progress["resume_reason"] for j in waiting}
        on = lifecycle.online() if "internet" in reasons else None
        bat = lifecycle.BATTERY() if cfg["battery_pause"] or "battery" in reasons else None
        for j in waiting:
            why = j.progress["resume_reason"]
            free = lifecycle.disk_free_gb(DATA_ROOT, Path(j.output_dir) if j.output_dir else None)
            ok = {"internet": bool(on), "battery": lifecycle.battery_ok(bat) or not cfg["battery_pause"],
                  "disk": free is None or free >= lifecycle.DISK_AGAIN_GB}[why]
            if ok and not self.running(j.id) and self._go_on(st, j, why):
                did["resumed"].append(j.id)
            elif why == "disk" and not ok and (need := lifecycle.disk_need_gb(free)) != j.progress.get("disk_need_gb"):
                st.update(j.id, progress={**j.progress, "disk_need_gb": need,  # the words follow the free space
                                          "notice": {"message": lifecycle.disk_words(need), "details": None}})
        runner = Runner(st, echo=False)
        for j in working:
            free = lifecycle.disk_free_gb(DATA_ROOT, Path(j.output_dir) if j.output_dir else None)
            if free is not None and free < lifecycle.DISK_MIN_GB:
                msg = f"Only {free:.1f} GB is free."
                if runner.wait_for(j.id, "disk", msg):
                    did["paused"].append(j.id)
            elif cfg["battery_pause"] and lifecycle.battery_low(bat) and j.state in (S.PREPARING, S.ASSEMBLING, S.EVALUATING):
                if runner.wait_for(j.id, "battery", f"Battery at {bat['percent']} %, not charging."):
                    did["paused"].append(j.id)
        return did

    def _go_on(self, st: Store, j, why: str) -> bool:
        p = {k: v for k, v in j.progress.items() if k not in WAIT_KEYS}
        st.update(j.id, progress=p)
        try:
            st.resume(j.id)
        except Exception:  # noqa: BLE001 - e.g. the user cancelled meanwhile
            log.exception("go on %s", j.id)
            return False
        words = {"internet": "the internet is back", "disk": "there is enough space again",
                 "battery": "the computer is charging", "restart": "Kodama started again"}[why]
        st.bus.resumed(j.id, why, f"{Path(j.file).stem}: continues now ({words}).")  # the app shows nothing for these
        self.run_job(j.id)
        return True

    def start_up(self) -> dict:
        """M8c, on engine start (after `Store.recover_stale`): jobs that were working when the engine stopped (crash,
        power loss, forced restart) are marked `restart`; with "Resume automatically on start" (default) they go on,
        else they stay "Paused · Resume". Orphaned remote runs are collected or stopped (`orphans`, in a thread)."""
        out: dict = {"resumed": [], "paused": []}
        from .providers.remote import REMOTE  # noqa: PLC0415

        for j in self.store.list({S.PAUSED, S.WAITING_GPU}):
            h = j.progress.get("remote") or {}
            follows = bool(h) and not h.get("closed") and j.gpu_provider in REMOTE
            if j.state == S.WAITING_GPU and not follows and not self.running(j.id):  # its thread died with the engine
                j = self.store.transition(j.id, S.PAUSED, "interrupted (engine stopped)", owner_pid=None)
            else:
                last = (self.store.history(j.id) or [{}])[-1]
                if not (j.state == S.PAUSED and (last.get("note") or "").startswith(("interrupted", "engine stopped"))
                        and time.time() - (last.get("ts") or 0) < lifecycle.RESTART_MAX_AGE_S):
                    continue  # paused by the user, or stopped long ago: never started again by itself
            if j.progress.get("resume_reason") in (*self.WAITS, "llm", "gpu"):
                continue  # it waits for something else; the tick continues it
            msg, _ = lifecycle.WORDS["restart"]
            self.store.update(j.id, progress={**j.progress, "resume_reason": "restart", "notice": {"message": msg}})
            out["paused"].append(j.id)
        if lifecycle.settings()["resume_on_start"]:
            for jid in list(out["paused"]):
                if self._go_on(self.store, self.store.get(jid), "restart"):
                    out["resumed"].append(jid)
        return out

    def orphans(self) -> dict:
        """Remote runs nobody follows any more: a finished run of a paused job is collected (its part's results are
        kept, so Resume does not redo it) and stopped; a run of a failed / finished / removed job is stopped; a
        Colab session of this app that no job knows is stopped. Running runs of paused jobs are left going."""
        from .providers.remote import REMOTE, ColabGPU  # noqa: PLC0415

        st = Store(persist_events=False)  # runs in its own thread
        try:
            return self._orphans(st, REMOTE, ColabGPU)
        finally:
            st.close()

    def _orphans(self, st: Store, REMOTE, ColabGPU) -> dict:  # noqa: N803
        out: dict = {"collected": [], "stopped": []}
        known: set[str] = set()
        runner = Runner(st, echo=False)
        for j in st.list():
            h = j.progress.get("remote") or {}
            if not h or h.get("closed") or h.get("provider") not in REMOTE:
                continue
            ref = h.get("session") or h.get("kernel")
            prov = gpus.get(h["provider"])
            if j.state in (S.WAITING_GPU, S.DUBBING):
                known.add(ref)  # followed again by reattach_remote
                continue
            try:
                if j.state == S.PAUSED:
                    import dataclasses  # noqa: PLC0415

                    me = dataclasses.replace(j, clip_id=h["rid"]) if h.get("rid") else j
                    h = prov.poll(me, dict(h))
                    rs = h.get("remote_state", "")
                    if not (rs in ("done", "finished") or rs.startswith("failed") or rs == "lost"):
                        known.add(ref)
                        continue
                    if "part" in h and rs != "lost":
                        rdir = runner.remote_dir(j)
                        zp = prov.fetch(me, h, rdir / f"p{h['part'] + 1:02d}_run{h.get('attempt', 1)}")
                        if zp:
                            from .core import parts  # noqa: PLC0415

                            parts.keep_results(rdir, h["part"], h["part_key"], zp)
                            out["collected"].append(j.id)
                prov.release(j, h)
                runner.set_remote(j, {**h, "closed": True, "orphan": True})
                out["stopped"].append(ref)
            except Exception:  # noqa: BLE001 - never block the start over one run
                log.exception("orphan run of %s", j.id)
        colab = gpus.get("colab")
        if isinstance(colab, ColabGPU):
            warm = (colab_share._warm() or {}).get("session")  # noqa: SLF001
            for name in colab.sessions():
                if name.startswith("kodama-") and name not in known and name != warm and name not in out["stopped"]:
                    colab.release(None, {"session": name})
                    out["stopped"].append(name)
        if out["collected"] or out["stopped"]:
            log.info("orphaned remote runs: %s", out)
        return out

    def pause_all(self) -> list[str]:
        """Tray "Pause all" / "Pause and quit": every working job pauses (remote GPU runs go on and are re-attached on
        Resume); nothing continues by itself until the user resumes."""
        done = []
        st = Store(persist_events=False)  # called from a worker thread
        try:
            for j in st.list():
                auto = {"resume_at", "resume_reason", "notice"} & set(j.progress)
                if j.state == S.PAUSED and auto:
                    st.update(j.id, progress={k: v for k, v in j.progress.items() if k not in auto})
                    done.append(j.id)
                elif j.state in self.WORKING or j.state == S.QUEUED and self.running(j.id):
                    try:
                        st.pause(j.id)
                        done.append(j.id)
                    except InvalidTransition:
                        pass
        finally:
            st.close()
        return done

    def shutdown(self, timeout: float = 45.0) -> None:
        self.awake.release()
        self.stop.set()
        end = time.time() + timeout
        for t in list(self.threads.values()):
            t.join(max(0.1, end - time.time()))
        self._unsub()


# ---------------------------------------------------------------------- middleware
@web.middleware
async def auth_and_errors(request: web.Request, handler):
    eng: Engine = request.app[ENGINE]
    if request.path != f"/{API}/events":  # the WebSocket may send its token as the first message
        got = request.headers.get("Authorization", "")
        if not hmac.compare_digest(got.encode(), f"Bearer {eng.token}".encode()):
            return err(401, "unauthorized", "Missing or wrong token.",
                       "Send Authorization: Bearer <token> (from the engine's first output line or engine.json).")
    try:
        return await handler(request)
    except web.HTTPException as e:
        if e.status == 404:
            return err(404, "not_found", f"No such endpoint: {request.method} {request.path}", "See docs/API.md.")
        if e.status == 405:
            return err(405, "method_not_allowed", f"{request.method} is not allowed on {request.path}", "See docs/API.md.")
        raise
    except KeyError as e:
        if not str(e.args[0] if e.args else "").startswith("no job"):
            log.exception("%s %s", request.method, request.path)
            return err(500, "internal_error", f"Unexpected error: KeyError {e}", f"See {logs_dir() / 'engine.log'}.")
        return err(404, "job_not_found", f"There is {e.args[0]}.", "List the jobs with GET /v1/jobs.")
    except InvalidTransition as e:
        return err(409, "invalid_transition", str(e), "Check the job's state first (GET /v1/jobs/{id}).")
    except service.BadRequest as e:
        return err(e.status, e.code, e.message, e.action)
    except gpus.GPUProviderError as e:
        return err(400, e.err.code, e.err.message, e.err.action)
    except json.JSONDecodeError:
        return err(400, "bad_json", "The body is not valid JSON.", "Send a JSON object (Content-Type: application/json).")
    except Exception as e:  # noqa: BLE001
        log.exception("%s %s", request.method, request.path)
        return err(500, "internal_error", f"Unexpected error: {type(e).__name__}: {str(e)[:200]}",
                   f"See {logs_dir() / 'engine.log'}.")


async def body(request: web.Request) -> dict:
    if not request.can_read_body:
        return {}
    d = await request.json()
    if not isinstance(d, dict):
        raise service.BadRequest("bad_request", "The body must be a JSON object.", "See docs/API.md for the fields.")
    return d


def _colab_ready() -> bool:
    try:
        return gpus.get("colab").status().get("status") == "ready"
    except Exception:  # noqa: BLE001
        return False


UNFINISHED_OUT = (S.DONE, S.FAILED, S.PARTIAL)


def run_orders(eng: Engine) -> dict[str, int]:
    """docs/API.md job.run_order: working now, then the Colab line by place, other waiting jobs, then the rest."""
    hold, wait = colab_share.line(eng.store)
    place = {j.id: k for k, j in enumerate(wait)}
    held = {j.id for j in hold}
    working = {S.PREPARING, S.DUBBING, S.ASSEMBLING, S.EVALUATING}

    def key(j) -> tuple:
        if j.id in held or (j.state in working and not (j.state == S.DUBBING and j.id in place)):
            return (0, 0, j.created_at)
        if j.id in place:
            return (1, place[j.id], j.created_at)
        if j.state == S.WAITING_GPU:
            return (2, 0, j.created_at)
        return (3, 0, j.created_at)

    todo = sorted((j for j in eng.store.list() if j.state not in UNFINISHED_OUT), key=key)
    return {j.id: k for k, j in enumerate(todo)}


def queue_out(eng: Engine, j) -> dict | None:
    """docs/API.md job.queue: a place in the Colab line (with wait_s / ready_s), or place 0 for the job that is
    setting up the session (setup_s)."""
    from .core import progress as jobprogress  # noqa: PLC0415

    q = colab_share.place(eng.store, j)
    r = Runner(eng.store, echo=False)
    if q is None:
        if j.state != S.WAITING_GPU or j.gpu_provider != "colab":
            return None
        try:
            _, setup = r.gpu_est(j)
        except Exception:  # noqa: BLE001
            setup = None
        return {"provider": "colab", "place": 0, "label": "Setting up the GPU",
                "setup_s": round(setup) if setup else None}
    try:
        w = r.colab_wait_s(j)  # GPU estimates are cached per job
        g, setup = r.gpu_est(j)
        st = jobprogress.stage_seconds(j, g, setup)
        ready = w + st[S.DUBBING] + st[S.ASSEMBLING] + st[S.EVALUATING] if w is not None else None
    except Exception:  # noqa: BLE001 - the place matters more than the wait
        w = ready = None
    return {**q, "wait_s": round(w) if w is not None else None, "ready_s": round(ready) if ready is not None else None}


def public_event(d: dict) -> dict:
    """An event for the app: an error's words without paths, job ids or commands (events.plain)."""
    e = d.get("error")
    if isinstance(e, dict):
        d = {**d, "error": public_error(e)}
    return d


def job_out(eng: Engine, jid: str, orders: dict[str, int] | None = None) -> dict:
    j = eng.store.get(jid)
    if orders is None:
        orders = run_orders(eng)
    r = j.progress.get("remote") or {}
    waiting = j.state == S.WAITING_GPU or (j.state == S.DUBBING and r.get("remote_state") in ("queued", "starting", "setup"))
    move_to = colab_share.move_offer(j, True, eng.store) if j.gpu_provider == "kaggle" else None
    if move_to and not _colab_ready():
        move_to = None
    ostate = None
    if j.output and j.state in (S.DONE, S.PARTIAL):
        ostate, now = follow.state(j.output, j.progress.get("output_id"))
        if ostate == "moved" and now:  # Windows: found again by its file ID
            j = eng.store.update(j.id, output=str(now))
            ostate = "ok"
        elif ostate == "ok" and sys.platform == "win32" and not j.progress.get("output_id"):
            if fid := follow.file_id(Path(j.output)):
                j = eng.store.update(j.id, progress={**j.progress, "output_id": fid})
    out = j.to_dict()
    if out.get("error"):
        out["error"] = public_error(out["error"])
    return {**out, "running": eng.running(jid), "eta": eng.eta(j), "waiting": waiting and j.gpu_provider != "manual",
            "notice": j.progress.get("notice"), "move_to": move_to, "source": j.progress.get("source"),
            "queue": queue_out(eng, j), "run_order": orders.get(j.id),
            "resume_at": j.progress.get("resume_at"), "resume_reason": j.progress.get("resume_reason"),
            "output_exists": ostate == "ok" if ostate else None, "output_state": ostate,
            "activity": j.progress.get("activity"),
            "manual": _manual_out(j),
            **_redub_out(eng, j),
            "llm_choice": j.progress.get("llm_choice") if j.progress.get("resume_reason") == "llm_choice" else None}


def _manual_out(j) -> dict | None:
    """A manual job waiting for its results: where its job zip is (docs/API.md "Manual GPU")."""
    if j.gpu_provider != "manual" or j.state not in (S.WAITING_GPU, S.PARTIAL) or not j.clip_id:
        return None
    return gpus.ManualGPU().where(j)


NOTEBOOK = "dub_generate.ipynb"


def fresh_notebook(dest: Path | None = None) -> dict:
    """The notebook of THIS engine (docs/API.md "Manual GPU"): copied anew on every call, older copies removed."""
    from importlib.metadata import version  # noqa: PLC0415

    from .paths import COLAB_DIR  # noqa: PLC0415

    ver = version("kodama-engine")
    d = dest or (app_dir() / "notebook")
    d.mkdir(parents=True, exist_ok=True)
    for old in d.glob("*.ipynb"):
        old.unlink()
    out = d / f"Kodama GPU worker {ver}.ipynb"
    out.write_bytes((COLAB_DIR / NOTEBOOK).read_bytes())
    return {"notebook": str(out), "version": ver, "colab_url": "https://colab.research.google.com/#create=true"}


def _redub_out(eng: Engine, j) -> dict:
    """Saved fixes, and while fixes are being re-dubbed: how many, and whether the next batch waits for it."""
    d = eng.store.review(j.id)
    run = d.get("running") or {}
    fixing = bool(j.progress.get("fixes")) and j.state not in (S.DONE, S.PARTIAL, S.FAILED)
    n = len(run.get("fixes") or {}) + len(run.get("names") or {}) or len(j.progress.get("redub_lines") or [])
    stopped = j.progress.get("redub_stopped") if j.state == S.DONE else None
    if stopped and stopped.get("error"):
        stopped = {**stopped, "error": public_error(stopped["error"])}
    return {"fixes_waiting": service.fixes_waiting(d), "redub_fixes": n if fixing else None,
            "fixes_queued": bool(d.get("queued")) and fixing, "redub_stopped": stopped,
            "disk_need_gb": j.progress.get("disk_need_gb") if j.progress.get("resume_reason") == "disk" else None}


async def in_thread(fn, *args):
    return await asyncio.get_running_loop().run_in_executor(None, fn, *args)


# ---------------------------------------------------------------------- handlers
routes = web.RouteTableDef()


@routes.get(f"/{API}/system")
async def system(request: web.Request) -> web.Response:
    return web.json_response(await in_thread(lambda: service.system(Meter())))


@routes.get(f"/{API}/keys")
async def get_keys(request: web.Request) -> web.Response:
    return web.json_response({"keys": appkeys.status()})


@routes.put(f"/{API}/keys")
async def put_keys(request: web.Request) -> web.Response:
    """The app's keys (from the keychain), in memory only (core/keys.py). Only sources come back."""
    b = await body(request)
    try:
        return web.json_response({"keys": appkeys.put(b)})
    except appkeys.BadKey as e:
        raise service.BadRequest("bad_key", str(e), "Send keys by name, e.g. {\"gemini\": \"...\"}.") from None


@routes.get(f"/{API}/llm")
async def get_llm(request: web.Request) -> web.Response:
    """M7d: the language-model providers, their order, limits and set-up state."""
    from . import llm_providers as lp  # noqa: PLC0415

    return web.json_response(await in_thread(lambda: lp.describe(Meter())))


@routes.put(f"/{API}/llm")
async def put_llm(request: web.Request) -> web.Response:
    from . import llm_providers as lp  # noqa: PLC0415

    b = await body(request)
    try:
        lp.put_settings(b)
    except lp.BadSettings as e:
        raise service.BadRequest("bad_option", str(e), "Check the providers and the server address.") from None
    return web.json_response(await in_thread(lambda: lp.describe(Meter())))


@routes.get(f"/{API}/llm/local")
async def llm_local(request: web.Request) -> web.Response:
    """M7d: Ollama / LM Studio running on this computer."""
    from . import llm_providers as lp  # noqa: PLC0415

    return web.json_response({"servers": await in_thread(lp.detect_local)})


@routes.get(f"/{API}/health")
async def get_health(request: web.Request) -> web.Response:
    from .core import health  # noqa: PLC0415

    return web.json_response(await in_thread(health.check))


@routes.post(f"/{API}/repair")
async def post_repair(request: web.Request) -> web.Response:
    from .core import health  # noqa: PLC0415

    b = await body(request)
    items = b.get("items")
    if items is not None and (not isinstance(items, list) or not all(isinstance(i, str) for i in items)):
        raise service.BadRequest("bad_option", "items must be a list of problem ids.", "Use the ids from GET /v1/health.")
    return web.json_response(await in_thread(health.repair, items))


@routes.post(f"/{API}/jobs")
async def create_jobs(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    b = await body(request)
    files, o = b.get("files"), b.get("options") or {}
    if not isinstance(files, list) or not files or not all(isinstance(f, str) for f in files):
        raise service.BadRequest("bad_request", "\"files\" must be a list of video paths.",
                                 "Example: {\"files\": [\"/Users/me/Videos/Episode 01.mkv\"]}.")
    jobs = []
    for f in files:
        def create(f: str = f):  # ffprobe runs here: off the event loop, with its own store connection
            st = Store(persist_events=False)
            try:
                return service.create_job(
                    st, f, start=o.get("start"), duration_s=o.get("duration"), keep_original=o.get("keep_original"),
                    sub_track=o.get("sub_track"), subs=o.get("subs"), gpu=o.get("gpu", "manual"),
                    gpu_type=o.get("gpu_type", preflight.DEFAULT_GPU), output_dir=b.get("output_dir"),
                    evaluate=o.get("evaluate", True), tts_quality=o.get("quality", "fast"),
                    gpu_fallback=o.get("gpu_fallback"), series=o.get("series"), mode=o.get("mode", "dub"),
                    audio_track=o.get("audio_track"), kaggle_parallel=o.get("kaggle_parallel", True),
                    source_language=o.get("source_language"), dub_anyway=o.get("dub_anyway") is True)
            finally:
                st.close()

        j = await in_thread(create)
        jobs.append(job_out(eng, j.id))
        if b.get("start"):
            eng.run_job(j.id)
    return web.json_response({"jobs": jobs}, status=201)


@routes.get(f"/{API}/jobs")
async def list_jobs(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    orders = run_orders(eng)
    return web.json_response({"jobs": [job_out(eng, j.id, orders) for j in eng.store.list()]})


@routes.get(f"/{API}/jobs/{{id}}")
async def get_job(request: web.Request) -> web.Response:
    return web.json_response(job_out(request.app[ENGINE], request.match_info["id"]))


LOG_MAX = 200_000  # the end of the log: enough for the last steps, small enough to show


@routes.get(f"/{API}/jobs/{{id}}/log")
async def job_log(request: web.Request) -> web.Response:
    """The job's step log as plain text ("Show log" in the app). Keys are never written to logs."""
    j = request.app[ENGINE].store.get(request.match_info["id"])
    f = logs_dir() / f"{j.id}.log"
    if not f.exists():
        return web.json_response({"text": "", "truncated": False})
    b = f.read_bytes()
    text = OLD_ENDING.sub("", b[-LOG_MAX:].decode(errors="replace"))
    return web.json_response({"text": text, "truncated": len(b) > LOG_MAX})


# The manual-notebook hints `prepare` printed in logs of jobs made before M8b ("No Google Drive for desktop found …
# Next steps: … uv run assemble"): not the app's words, and wrong for a job Kodama runs by itself.
OLD_ENDING = re.compile(r"(?:No Google Drive for desktop found:[^\n]*\n(?:or upload it in the notebook[^\n]*\n)?)?"
                        r"\s*Next steps:\n(?:[ \t]+\d\.[^\n]*\n)+", re.M)


@routes.delete(f"/{API}/jobs/{{id}}")
async def delete_job(request: web.Request) -> web.Response:
    """Remove a job from the list. Its dubbed video and caches stay (cleanup: /v1/storage)."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    remote_open = bool((j.progress.get("remote") or {}).get("session") or (j.progress.get("remote") or {}).get("kernel")) \
        and not (j.progress.get("remote") or {}).get("closed")
    if eng.running(j.id) or j.state in (S.PREPARING, S.ASSEMBLING, S.EVALUATING) or \
            (j.state in (S.WAITING_GPU, S.DUBBING) and remote_open):
        return err(409, "job_busy", f"The job is {j.state.value.replace('_', ' ')}.", "Cancel it first, then remove it.")
    eng.store.delete(j.id)
    eng._est.pop(j.id, None)  # noqa: SLF001
    (storage.thumbs_dir() / f"{j.id}.jpg").unlink(missing_ok=True)
    return web.json_response({"ok": True, "id": j.id})


@routes.get(f"/{API}/jobs/{{id}}/thumbnail")
async def thumbnail(request: web.Request) -> web.StreamResponse:
    """A JPEG frame of the job's video (320 px wide), made once with ffmpeg and kept in <app-data>/thumbs/."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    out = storage.thumbs_dir() / f"{j.id}.jpg"
    if not out.exists():
        o = j.options
        if o.get("start"):
            from .prepare import parse_time  # noqa: PLC0415

            at = parse_time(str(o["start"])) + min(5.0, float(o.get("duration") or 10) / 2)
        else:
            at = max(5.0, 0.1 * float(o.get("duration") or 0))

        def make() -> int:
            return subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{at:.2f}", "-i", j.file, "-frames:v", "1",
                                   "-vf", "scale=320:-2", "-q:v", "4", "-y", str(out)],
                                  stdin=subprocess.DEVNULL, capture_output=True, timeout=60).returncode

        try:
            code = await in_thread(make)
        except (OSError, subprocess.TimeoutExpired):
            code = -1
        if code or not out.exists():
            return err(404, "not_found", "No preview could be made for this video.", "Nothing to do: the job works without it.")
    return web.FileResponse(out, headers={"Content-Type": "image/jpeg", "Cache-Control": "max-age=86400"})


@routes.get(f"/{API}/jobs/{{id}}/events")
async def job_events(request: web.Request) -> web.Response:
    """Catch-up after a reconnect: the job's last events (same objects as the WebSocket)."""
    eng: Engine = request.app[ENGINE]
    jid = eng.store.get(request.match_info["id"]).id
    limit = min(500, int(request.query.get("limit", 50)))
    return web.json_response({"events": [public_event(e) for e in eng.store.events(jid, limit)],
                              "history": eng.store.history(jid)})


@routes.post(f"/{API}/jobs/{{id}}/{{action:start|pause|resume|cancel}}")
async def job_action(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j, action = eng.store.get(request.match_info["id"]), request.match_info["action"]
    b = await body(request)
    if action in ("start", "resume", "cancel") and "resume_at" in j.progress:  # the user decides now
        eng.store.update(j.id, progress={k: v for k, v in j.progress.items()
                                         if k not in ("resume_at", "resume_reason", "notice", "llm_choice")})
        j = eng.store.get(j.id)
    if action == "start":
        if eng.running(j.id) and j.state not in (S.PAUSED, S.FAILED):
            return web.json_response(job_out(eng, j.id))  # already being worked on
        j = service.ready_to_start(eng.store, j, b.get("gpu"))
        eng.run_job(j.id)
        return web.json_response(job_out(eng, j.id), status=202)
    if action == "pause":
        eng.store.pause(j.id)  # the job's thread notices and stops (a remote GPU run goes on); twice is fine
    elif action == "resume" and j.state == S.DONE and j.progress.get("redub_stopped"):
        stopped = j.progress["redub_stopped"]  # "Re-dub of 6 fixes stopped · Resume": the waiting fixes again
        await in_thread(_with_store, lambda st: eng.apply_saved(st, st.get(j.id), stopped.get("line_ids") or []))
        return web.json_response(job_out(eng, j.id), status=202)
    elif action == "resume":
        eng.store.resume(j.id)
        eng.run_job(j.id)
    else:
        eng.store.cancel(j.id)  # the thread stops its step; a Colab GPU is released
        if not eng.running(j.id):  # nothing will notice: a cancelled re-dub of fixes goes back to the finished dub
            await in_thread(_with_store, lambda st: eng.next_batch(st, j.id))
    return web.json_response(job_out(eng, j.id))


@routes.post(f"/{API}/notebook")
async def notebook(request: web.Request) -> web.Response:
    return web.json_response(await in_thread(fresh_notebook))


@routes.post(f"/{API}/jobs/{{id}}/results")
async def job_results(request: web.Request) -> web.Response:
    """A manual job: the results zip the notebook saved (docs/API.md "Manual GPU")."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    f = (await body(request)).get("file")
    if j.state not in (S.WAITING_GPU, S.PARTIAL):
        raise InvalidTransition(j.id, j.state, S.DUBBING)
    if not isinstance(f, str) or not f.lower().endswith(".zip") or not Path(f).is_file():
        raise service.BadRequest("bad_request", "That file does not exist or is not a .zip file.",
                                 "Choose the …_results.zip file the notebook saved.")
    try:
        await in_thread(gpus.read_results, Path(f), j.clip_id)
    except gpus.GPUProviderError as e:
        return err(400, e.err.code, e.err.message, e.err.action)
    eng.run_job(j.id, results=Path(f))
    return web.json_response(job_out(eng, j.id), status=202)


@routes.post(f"/{API}/jobs/{{id}}/output")
async def job_locate(request: web.Request) -> web.Response:
    """"Locate file…": the dubbed video of a finished job was moved by the user."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    f = (await body(request)).get("file")
    if j.state not in (S.DONE, S.PARTIAL):
        raise InvalidTransition(j.id, j.state, j.state)
    if not isinstance(f, str) or not f.lower().endswith(".mkv") or not Path(f).is_file():
        raise service.BadRequest("bad_request", "That file does not exist or is not an MKV video.",
                                 "Choose the dubbed .mkv file.")
    tag = await in_thread(follow.job_tag, Path(f))
    if tag and tag != j.id:
        raise service.BadRequest("other_dub", "That file is the dub of another video.", "Choose the dub of this video.")
    eng.store.update(j.id, output=str(Path(f)))
    return web.json_response(job_out(eng, j.id))


@routes.post(f"/{API}/jobs/{{id}}/prepare")
async def job_prepare_again(request: web.Request) -> web.Response:
    """A dub found again whose dub cache was cleared: prepare it again (no GPU), then Fix works."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    if j.state not in (S.DONE, S.PARTIAL):
        raise InvalidTransition(j.id, j.state, j.state)
    eng.prepare_again(j.id)
    return web.json_response(job_out(eng, j.id), status=202)


@routes.post(f"/{API}/jobs/{{id}}/move")
async def job_move(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    gpu = b.get("gpu")
    if gpu not in gpus.PROVIDERS or gpu == j.gpu_provider:
        raise service.BadRequest("bad_request", f"Cannot move this job to {gpu!r}.", "Send {\"gpu\": \"colab\"}.")
    if j.state != S.WAITING_GPU:
        raise InvalidTransition(j.id, j.state, S.WAITING_GPU)
    eng.store.update(j.id, gpu_provider=gpu, progress={**j.progress, "notice": {
        "message": f"Moved to {gpu.capitalize()}.", "details": f"Left the {j.gpu_provider} queue while waiting for a GPU."}})
    if not eng.running(j.id):
        eng.run_job(j.id)  # else the job's thread sees the move, leaves the old queue and starts there
    return web.json_response(job_out(eng, j.id))


@routes.get(f"/{API}/jobs/{{id}}/preflight")
async def get_preflight(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    est = await in_thread(preflight.estimate, j)
    return web.json_response(est.to_dict())


@routes.get(f"/{API}/jobs/{{id}}/lines")
async def get_lines(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    return web.json_response(await in_thread(service.lines, j))


@routes.patch(f"/{API}/jobs/{{id}}/lines")
async def patch_lines(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    if eng.running(j.id) and j.state in (S.PREPARING, S.ASSEMBLING):
        return err(409, "job_busy", "The job is preparing or assembling right now.", "Try again when it has finished that step.")
    return web.json_response(await in_thread(service.patch_lines, j, b.get("lines")))


def _lid(request: web.Request, key: str = "line") -> int:
    try:
        return int(request.match_info[key])
    except ValueError:
        raise service.BadRequest("bad_request", f"\"{key}\" must be a number.", "Use the ids from /lines.") from None


@routes.get(f"/{API}/jobs/{{id}}/lines/{{line}}/voices")
async def line_voices(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    return web.json_response(await in_thread(quickfix.voices, j, _lid(request)))


@routes.post(f"/{API}/jobs/{{id}}/lines/{{line}}/adapt")
async def line_adapt(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    b = await body(request)
    return web.json_response(await in_thread(quickfix.adapt, j, _lid(request), b.get("mode")))


@routes.post(f"/{API}/jobs/{{id}}/describe")
async def describe(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    b = await body(request)
    at = b.get("at_s")
    if at is not None and not isinstance(at, (int, float)):
        raise service.BadRequest("bad_request", "\"at_s\" must be seconds.", "Send the player position, or leave it out.")
    return web.json_response(await in_thread(quickfix.describe, j, b.get("text"), at))


@routes.get(f"/{API}/jobs/{{id}}/lines/{{line}}/versions")
async def line_versions(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    return web.json_response(lineversions.listing(j, _lid(request)))


@routes.get(f"/{API}/jobs/{{id}}/lines/{{line}}/versions/{{n}}/audio")
async def line_version_audio(request: web.Request) -> web.StreamResponse:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    p = lineversions.audio_path(j, _lid(request), _lid(request, "n"))
    if p is None:
        return err(404, "version_not_found", "That version's voice was not kept.", "Use a version with \"audio\": true.")
    return web.FileResponse(p, headers={"Content-Type": "audio/wav"})


@routes.post(f"/{API}/jobs/{{id}}/lines/{{line}}/versions/{{n}}/revert")
async def line_version_revert(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    if eng.running(j.id) and j.state in (S.PREPARING, S.ASSEMBLING):
        return err(409, "job_busy", "The job is preparing or assembling right now.", "Try again when it has finished that step.")
    return web.json_response(await in_thread(service.revert_line, j, _lid(request), _lid(request, "n")))


@routes.get(f"/{API}/jobs/{{id}}/media")
async def get_media(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    m = await in_thread(review.media, j)
    if m is None:
        return err(404, "no_output", "This job has no dubbed video yet.", "Wait until it is done (or partly done).")
    return web.json_response(m)


@routes.get(f"/{API}/jobs/{{id}}/names")
async def get_names(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    return web.json_response(await in_thread(lambda: review.names(j, service.lines(j)["lines"])))


@routes.patch(f"/{API}/jobs/{{id}}/names")
async def patch_names(request: web.Request) -> web.Response:
    j = request.app[ENGINE].store.get(request.match_info["id"])
    b = await body(request)

    def work() -> dict:
        rows = service.lines(j)["lines"]
        review.set_names(j, rows, b.get("names"))
        return review.names(j, rows)

    return web.json_response(await in_thread(work))


def _line_ids(raw) -> list[int]:
    if isinstance(raw, str):
        raw = [x for x in raw.split(",") if x.strip()]
    try:
        return [int(x) for x in raw or []]
    except (TypeError, ValueError):
        raise service.BadRequest("bad_request", "\"line_ids\" must be line numbers.", "Use the ids from /lines.") from None


def _estimate(st: Store, j, ids: list[int], history: list[dict]) -> dict:
    return review.redub_estimate(j, ids, history, st)  # st: this thread's own store (past runs' times)


@routes.get(f"/{API}/jobs/{{id}}/redub")
async def redub_estimate(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    ids = _line_ids(request.query.get("line_ids", ""))
    return web.json_response(await in_thread(_with_store, _estimate, j, ids, eng.store.history(j.id)))


@routes.post(f"/{API}/jobs/{{id}}/redub")
async def redub(request: web.Request) -> web.Response:
    """Re-run the job with the saved line fixes: prepare applies them, the GPU regenerates the lines
    whose text/voice changed (the rest come from the cache), then assemble. 202 + the job."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    ids = _line_ids(b.get("line_ids"))
    if b.get("when") == "after":  # "Apply when this finishes": the saved fixes start by themselves afterwards
        if not _fixing(eng, j):
            return err(409, "nothing_running", "No re-dub of fixes is running.", "Apply the fixes now.")
        service.queue_review_work(eng.store, j.id, ids)
        return web.json_response(job_out(eng, j.id), status=202)
    if eng.running(j.id) or j.state not in (S.DONE, S.PARTIAL, S.FAILED):
        return err(409, "job_busy", f"The job is {j.state.value}.", "Re-dub a job that is done, partial or failed.")
    await start_redub(eng, j, ids, {"fixes": True})
    service.applied_review_work(eng.store, j.id, ids)  # applied: the fixes move to "running" until it ends
    return web.json_response(job_out(eng, j.id), status=202)


def _fixing(eng: Engine, j) -> bool:
    return bool(j.progress.get("fixes")) and (eng.running(j.id) or j.state not in (S.DONE, S.PARTIAL, S.FAILED))


def start_redub_sync(eng: Engine, st: Store, j, ids: list[int], extra: dict | None = None) -> None:
    """start_redub from a worker thread with its own store (the queued batch after a re-dub, `Engine.next_batch`)."""
    try:
        est = review.redub_estimate(j, ids, st.history(j.id), st)
        eng._est[j.id] = (True, est["setup_s"] + est["gpu_s"], est["setup_s"])
        plan = est["stages"]
    except Exception:  # noqa: BLE001
        log.exception("redub estimate %s", j.id)
        plan = None
    try:
        lineversions.snapshot(j, ids)
    except Exception:  # noqa: BLE001
        log.exception("versions %s", j.id)
    p = {"redub_lines": ids, "plan": plan} if plan else {"redub_lines": ids}
    if j.output:  # Watch & review keeps playing the last video while the re-dub runs
        p["previous_output"] = j.output
    st.transition(j.id, S.QUEUED, f"re-dub {len(ids)} line(s)" if ids else "re-dub",
                  progress={**p, **(extra or {})}, output=None)
    eng.run_job(j.id)


async def start_redub(eng: Engine, j, ids: list[int], extra: dict | None = None) -> None:
    """The re-dub of `ids` (docs/API.md): estimate for the progress bar, line versions, then QUEUED + run.
    `extra`: more progress fields (M7e `improve`: prepare writes the lower-grade lines again)."""
    try:  # job.eta counts with the re-dub's own estimate, not a whole new dub
        est = await in_thread(_with_store, _estimate, j, ids, eng.store.history(j.id))
        eng._est[j.id] = (True, est["setup_s"] + est["gpu_s"], est["setup_s"])
        plan = est["stages"]
    except Exception:  # noqa: BLE001 - only the progress bar depends on it
        log.exception("redub estimate %s", j.id)
        plan = None
    try:  # keep each changed line as it is now, so it can be reverted (docs/API.md "Line versions")
        await in_thread(lineversions.snapshot, j, ids)
    except Exception:  # noqa: BLE001 - the re-dub itself does not depend on it
        log.exception("versions %s", j.id)
    p = {"redub_lines": ids, "plan": plan} if plan else {"redub_lines": ids}
    if j.output:  # Watch & review keeps playing the last video while the re-dub runs
        p["previous_output"] = j.output
    eng.store.transition(j.id, S.QUEUED, f"re-dub {len(ids)} line(s)" if ids else "re-dub",
                         progress={**p, **(extra or {})}, output=None)
    eng.run_job(j.id)


# ---------------------------------------------------------------------- M7e: model quality, style, What happened?
def _redub_ok(eng: Engine, j) -> bool:
    return not eng.running(j.id) and j.state in (S.DONE, S.PARTIAL, S.FAILED)


@routes.post(f"/{API}/jobs/{{id}}/llm-choice")
async def llm_choice(request: web.Request) -> web.Response:
    """Answer "the best language model isn't available" for this job: continue with the next model, wait for the
    best one (the job continues by itself after `reset_at`), or use another set-up provider first."""
    from . import llm_providers as lp  # noqa: PLC0415

    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    choice, prov = b.get("choice"), b.get("provider")
    if choice not in ("continue", "wait", "provider"):
        raise service.BadRequest("bad_request", "\"choice\" must be continue, wait or provider.", "See docs/API.md.")
    if choice == "provider" and (prov not in lp.KINDS or not lp.configured(prov)):
        raise service.BadRequest("bad_option", "That language model is not set up.",
                                 "Pick one of the providers the question lists.")
    if j.state != S.PAUSED or j.progress.get("resume_reason") != "llm_choice":
        return err(409, "no_choice", "This job is not waiting for a choice.", "Nothing to do.")
    if choice == "wait":
        from .core import quota  # noqa: PLC0415

        p = {k: v for k, v in j.progress.items() if k != "llm_choice"}
        p["resume_reason"] = "llm_best"
        at = (j.progress.get("llm_choice") or {}).get("reset_at") or j.progress.get("resume_at")
        if at:
            p["resume_at"] = round(at)  # not the ask timeout: wait for the best model itself
        p["notice"] = {"message": "Waiting for the best language model. Continues by itself"
                                  + (f" {quota.at_when(at)}." if at else "."), "details": None}
        eng.store.update(j.id, progress=p)
        return web.json_response(job_out(eng, j.id))
    opts = {**j.options, "llm_policy": "continue"}
    if choice == "provider":
        opts["llm_first"] = prov
    eng.store.update(j.id, options=opts, progress={k: v for k, v in j.progress.items()
                                                   if k not in ("resume_at", "resume_reason", "notice", "llm_choice")})
    eng.store.resume(j.id)
    eng.run_job(j.id)
    return web.json_response(job_out(eng, j.id))


def _improve_offer(st: Store, j, history: list[dict]) -> dict:
    from .core import improve  # noqa: PLC0415

    try:
        rows = service.lines(j)["lines"]
    except service.BadRequest:
        rows = []
    o = improve.offer(j, rows)
    if not o:
        return {"count": 0, "line_ids": [], "model": None, "grade": None, "estimate": None}
    return {**o, "estimate": review.redub_estimate(j, o["line_ids"], history, st)}


@routes.get(f"/{API}/jobs/{{id}}/improve")
async def get_improve(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    return web.json_response(await in_thread(_with_store, _improve_offer, j, eng.store.history(j.id)))


@routes.post(f"/{API}/jobs/{{id}}/improve")
async def post_improve(request: web.Request) -> web.Response:
    """Re-dub only the lines a lower-grade model wrote, with the best model that answers now. 202 + the job."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    if not _redub_ok(eng, j):
        return err(409, "job_busy", f"The job is {j.state.value}.", "Improve a job that is done, partial or failed.")
    o = await in_thread(_with_store, _improve_offer, j, eng.store.history(j.id))
    if not o["count"]:
        return err(409, "nothing_to_improve", "No lines to improve right now.",
                   "Lines are improved once a better language model than the one that wrote them answers again.")
    await start_redub(eng, j, o["line_ids"], {"improve": True})
    return web.json_response(job_out(eng, j.id), status=202)


def _revoice_offer(st: Store, j, history: list[dict]) -> dict:
    ids = service.revoice_lines(j)
    return {"count": len(ids), "line_ids": ids,
            "estimate": review.redub_estimate(j, ids, history, st) if ids else None}


@routes.get(f"/{API}/jobs/{{id}}/revoice")
async def get_revoice(request: web.Request) -> web.Response:
    """v1.0.5 "Re-voice with original voices": the lines of an older dub whose voice was chosen by a character name,
    and the re-dub estimate (`count: 0` when there is nothing)."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    return web.json_response(await in_thread(_with_store, _revoice_offer, j, eng.store.history(j.id)))


@routes.post(f"/{API}/jobs/{{id}}/revoice")
async def post_revoice(request: web.Request) -> web.Response:
    """Re-dub those lines with the name-free voice references; the GPU regenerates only lines whose reference
    changes (the others are cached). 202 + the job."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    if not _redub_ok(eng, j):
        return err(409, "job_busy", f"The job is {j.state.value}.", "Re-voice a job that is done, partial or failed.")
    o = await in_thread(_with_store, _revoice_offer, j, eng.store.history(j.id))
    if not o["count"]:
        return err(409, "nothing_to_revoice", "Every line already uses its own original voice.", "Nothing to do.")
    await start_redub(eng, j, o["line_ids"], {"revoice": True})
    return web.json_response(job_out(eng, j.id), status=202)


@routes.post(f"/{API}/jobs/{{id}}/ask")
async def ask_kodama(request: web.Request) -> web.Response:
    """M7e part 2 "Ask Kodama": a proposal of concrete changes (fixed actions only); nothing is saved or run."""
    from .core import ask  # noqa: PLC0415

    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    rng, at = b.get("range"), b.get("at_s")
    if rng is not None and not (isinstance(rng, list) and len(rng) == 2
                                and all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in rng)):
        raise service.BadRequest("bad_request", "\"range\" must be [from_s, to_s].", "Send the picked time range or leave it out.")
    if at is not None and (not isinstance(at, (int, float)) or isinstance(at, bool)):
        raise service.BadRequest("bad_request", "\"at_s\" must be seconds.", "Send the player position, or leave it out.")
    hist = eng.store.history(j.id)

    def run(st: Store) -> dict:
        return ask.ask(j, b.get("text"), rng, at, bool(b.get("allow_lower")),
                       estimate=lambda ids: review.redub_estimate(j, ids, hist, st))

    return web.json_response(await in_thread(_with_store, run))


@routes.get(f"/{API}/jobs/{{id}}/review")
async def get_review_work(request: web.Request) -> web.Response:
    """The saved Watch & review work (fixes waiting, marks, drafts, the dismissed clarity offer)."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    return web.json_response(service.review_work(eng.store, j.id))  # the store lives on this thread


@routes.put(f"/{API}/jobs/{{id}}/review")
async def put_review_work(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    return web.json_response(service.save_review_work(eng.store, j.id, await body(request)))


@routes.post(f"/{API}/jobs/{{id}}/clarity")
async def clarity_check(request: web.Request) -> web.Response:
    """Dub quality: the clarity check on a job's script + proposed rewrites (one batched request, no GPU, nothing saved)."""
    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    b = await body(request)
    ids = b.get("line_ids")
    if ids is not None and not (isinstance(ids, list) and all(isinstance(i, int) and not isinstance(i, bool) for i in ids)):
        raise service.BadRequest("bad_request", "\"line_ids\" must be a list of line ids.", "Send the ids or leave it out.")
    return web.json_response(await in_thread(service.clarity_check, j, ids))


@routes.post(f"/{API}/jobs/{{id}}/explain")
async def explain_job(request: web.Request) -> web.Response:
    """"What happened?" for a failed job: plain explanation + next steps (scrubbed log lines to the LLM, or the
    job's own plain message without one)."""
    from .core import explain  # noqa: PLC0415

    eng: Engine = request.app[ENGINE]
    j = eng.store.get(request.match_info["id"])
    f = logs_dir() / f"{j.id}.log"
    text = OLD_ENDING.sub("", f.read_bytes()[-LOG_MAX:].decode(errors="replace")) if f.exists() else ""
    return web.json_response(await in_thread(explain.explain, j, text))


def _style_series(request: web.Request, b: dict | None = None) -> str:
    try:
        return seriesmod.by_id(request.match_info["id"])
    except seriesmod.SeriesNotFound:
        name = (b or {}).get("name")
        if isinstance(name, str) and name.strip() and seriesmod.sid(name.strip()) == request.match_info["id"]:
            return " ".join(name.split())[:80]  # a new series (named when adding a video): created now
        raise service.NotFound("series_not_found", f"There is no series {request.match_info['id']}.",
                               "List the series with GET /v1/series.") from None


def _style_out(st: Store, name: str, old: dict, new: dict, eng: Engine | None = None) -> dict:
    """The style and, per finished job of this series, the lines the change can alter + the re-dub estimate."""
    from . import glossary  # noqa: PLC0415
    from .core import style  # noqa: PLC0415

    jobs = []
    if old != new:
        for j in st.list({S.DONE, S.PARTIAL}):
            if glossary.series_for(Path(j.file).stem) != name:
                continue
            try:
                rows = service.lines(j)["lines"]
            except service.BadRequest:
                continue
            ids = style.affected(rows, old, new)
            if ids:
                jobs.append({"job": j.id, "title": Path(j.file).stem, "line_ids": ids, "count": len(ids),
                             "estimate": review.redub_estimate(j, ids, st.history(j.id), st)})
    return {"series": {"id": seriesmod.sid(name), "name": name}, "style": new, "choices": style.CHOICES,
            "default": style.DEFAULT, "redub": jobs}


@routes.get(f"/{API}/series/{{id}}/style")
async def get_style(request: web.Request) -> web.Response:
    from .core import style  # noqa: PLC0415

    name = _style_series(request, dict(request.query))
    s = await in_thread(style.get, name)
    return web.json_response({"series": {"id": seriesmod.sid(name), "name": name}, "style": s,
                              "choices": style.CHOICES, "default": style.DEFAULT, "redub": []})


@routes.put(f"/{API}/series/{{id}}/style")
async def put_style(request: web.Request) -> web.Response:
    """Change the series' translation style (also an Ask Kodama action). Never re-dubs: the answer lists the finished
    episodes whose lines it can change, with estimates; POST …/style/redub starts those re-dubs."""
    from .core import style  # noqa: PLC0415

    eng: Engine = request.app[ENGINE]
    b = await body(request)
    name = _style_series(request, b)
    changes = {k: v for k, v in b.items() if k != "name"}
    try:
        old, new = await in_thread(style.put, name, changes)
    except style.BadStyle as e:
        raise service.BadRequest("bad_option", str(e), "honorifics: drop|keep, register: casual|formal, "
                                                         "language: mild|strong.") from None
    return web.json_response(await in_thread(_with_store, _style_out, name, old, new, eng))


@routes.post(f"/{API}/series/{{id}}/style/redub")
async def style_redub(request: web.Request) -> web.Response:
    """Re-dub the lines a style change can alter, for the jobs the user ticked ({"jobs": [{"job", "line_ids"}]})."""
    eng: Engine = request.app[ENGINE]
    _style_series(request)
    b = await body(request)
    started = []
    for item in b.get("jobs") or []:
        if not isinstance(item, dict):
            continue
        j = eng.store.get(str(item.get("job")))
        if _redub_ok(eng, j):
            await start_redub(eng, j, _line_ids(item.get("line_ids")))
            started.append(job_out(eng, j.id))
    return web.json_response({"jobs": started}, status=202)


# Documented API requests behind Kodama's actions (docs/API.md "Actions"); Ask Kodama itself (core/ask.py) only
# proposes changes the app applies with these and the line / name requests after the user's OK.
ACTIONS = [
    {"id": "set_translation_style", "method": "PUT", "path": "/v1/series/{series}/style",
     "description": "Change a series' translation style (honorifics drop|keep, register casual|formal, "
                    "language mild|strong). Re-dubs nothing; the answer lists what a re-dub would change.",
     "params": {"series": "series id", "honorifics": ["drop", "keep"], "register": ["casual", "formal"],
                "language": ["mild", "strong"]}},
    {"id": "redub_for_style", "method": "POST", "path": "/v1/series/{series}/style/redub",
     "description": "Re-dub the lines a style change affects (only after the user agreed to the estimate).",
     "params": {"series": "series id", "jobs": "[{job, line_ids}] from the style answer"}},
    {"id": "improve_lines", "method": "POST", "path": "/v1/jobs/{job}/improve",
     "description": "Re-dub the lines a lower-grade language model wrote, with the best one (after the user agreed).",
     "params": {"job": "job id"}},
    {"id": "explain_failure", "method": "POST", "path": "/v1/jobs/{job}/explain",
     "description": "Explain why a job failed, in plain words, with next steps.", "params": {"job": "job id"}},
]


@routes.get(f"/{API}/actions")
async def actions(request: web.Request) -> web.Response:
    return web.json_response({"actions": ACTIONS})


# ---------------------------------------------------------------------- GPU settings + warm-up (M6c)
def _gpu_settings() -> dict:
    per_h = Meter().units_per_hour("colab", preflight.DEFAULT_GPU)
    return {**colab_share.settings(), "idle_units_per_10min": round(per_h / 6, 2), "env_cache": gpu_cache.public()}


def _lifecycle_out(eng: Engine) -> dict:
    return {"settings": lifecycle.settings(), "keep_awake": eng.awake.held, "online": lifecycle.online(30),
            "battery": lifecycle.BATTERY(), "disk_free_gb": (round(f, 1) if (f := lifecycle.disk_free_gb(DATA_ROOT))
                                                           is not None else None)}


@routes.get(f"/{API}/lifecycle")
async def get_lifecycle(request: web.Request) -> web.Response:
    """M8c: "Resume automatically on start", "Pause when the battery is low", and what the engine sees now."""
    return web.json_response(await in_thread(_lifecycle_out, request.app[ENGINE]))


@routes.put(f"/{API}/lifecycle")
async def put_lifecycle(request: web.Request) -> web.Response:
    b = await body(request)
    try:
        lifecycle.save_settings({k: b[k] for k in lifecycle.DEFAULTS if k in b})
    except ValueError as e:
        raise service.BadRequest("bad_option", f"{e}.", "Send true or false.") from e
    return web.json_response(await in_thread(_lifecycle_out, request.app[ENGINE]))


@routes.post(f"/{API}/jobs/pause-all")
async def pause_all(request: web.Request) -> web.Response:
    """M8c tray "Pause all" / quit "Pause and quit"."""
    eng: Engine = request.app[ENGINE]
    return web.json_response({"paused": await in_thread(eng.pause_all)})


@routes.get(f"/{API}/gpu/settings")
async def get_gpu_settings(request: web.Request) -> web.Response:
    return web.json_response(await in_thread(_gpu_settings))


@routes.put(f"/{API}/gpu/settings")
async def put_gpu_settings(request: web.Request) -> web.Response:
    b = await body(request)
    ec = b.get("env_cache")
    if ec is not None and (not isinstance(ec, dict) or any(k not in gpu_cache.PROVIDERS or not isinstance(v, bool)
                                                           for k, v in ec.items())):
        raise service.BadRequest("bad_option", "env_cache must map colab / kaggle to true or false.",
                                 "Send {\"env_cache\": {\"colab\": true}}.")
    try:
        colab_share.save_settings({k: b[k] for k in ("keep_after_min", "warmup_on_fix", "colab_plan") if k in b})
    except ValueError as e:
        raise service.BadRequest("bad_option", f"{e}.", "keep_after_min: 0 or 10; warmup_on_fix: true or false; "
                                 "colab_plan: free, pro or pro_plus.") from e
    for prov, on in (ec or {}).items():
        try:
            await in_thread(gpu_cache.set_on, prov, on)
        except gpu_cache.NotAvailable:
            raise service.BadRequest("not_available", gpu_cache.NOT_AVAILABLE[prov],
                                     "Use it with Kaggle for now.") from None
        except gpu_cache.BusyError:
            raise service.Conflict("busy", "Kodama is still deleting the stored GPU setup.",
                                   "Wait a moment, then try again.") from None
    return web.json_response(await in_thread(_gpu_settings))


@routes.post(f"/{API}/gpu/cache/{{provider}}/delete")
async def gpu_cache_delete(request: web.Request) -> web.Response:
    """docs/API.md "Speed up GPU setup": turn it off and delete the stored copy."""
    prov = request.match_info["provider"]
    if prov not in gpu_cache.PROVIDERS:
        raise service.NotFound("not_found", "No such GPU provider.", "Use kaggle.")
    try:
        await in_thread(gpu_cache.delete, prov, gpus.get("kaggle"))
    except gpu_cache.NotAvailable:
        raise service.BadRequest("not_available", gpu_cache.NOT_AVAILABLE[prov], "Nothing is stored there.") from None
    except gpu_cache.BusyError:
        raise service.Conflict("busy", "Kodama is still deleting the stored GPU setup.",
                               "Wait a moment, then try again.") from None
    return web.json_response(await in_thread(_gpu_settings), status=202)


WARMUP_MAX_S = 1800.0


def start_warmup(eng: Engine, gpu: str = "T4") -> str:
    """docs/API.md `POST /v1/gpu/warmup`: a set-up Colab session for the next job, in the background."""
    with colab_share.LOCK:
        st = colab_share.warm_state()
        if st:
            return st
        hold, wait = colab_share.line(eng.store)
        if hold or wait:
            return "busy"
        if not _colab_ready():
            return "unavailable"
        colab_share.put_warm(gpus.get("colab").WARM, gpu, keep_s=WARMUP_MAX_S, state="warming")

    def work() -> None:
        prov = gpus.get("colab")
        try:
            name = prov.warmup(gpu)
            keep = max(10, colab_share.settings()["keep_after_min"]) * 60
            colab_share.put_warm(name, gpu, keep_s=keep)
            log.info("warm-up: Colab session %s is set up (kept %d min)", name, keep // 60)
        except Exception:  # noqa: BLE001 - a warm-up is only a head start
            log.exception("warm-up")
            colab_share.drop_warm(prov.WARM)

    threading.Thread(target=work, daemon=True).start()
    return "warming"


@routes.post(f"/{API}/gpu/warmup")
async def gpu_warmup(request: web.Request) -> web.Response:
    b = await body(request)
    if b.get("gpu", "colab") != "colab":
        raise service.BadRequest("bad_request", "Only Colab can be warmed up.", "Send {\"gpu\": \"colab\"}.")
    eng: Engine = request.app[ENGINE]
    return web.json_response({"status": await in_thread(start_warmup, eng)}, status=202)


@routes.get(f"/{API}/gpu/local")
async def get_local_gpu(request: web.Request) -> web.Response:
    """M7d "This computer": the hardware check, the download (sizes, progress) and its state."""
    return web.json_response(await in_thread(local_gpu.status))


@routes.post(f"/{API}/gpu/local/install")
async def install_local_gpu(request: web.Request) -> web.Response:
    """Start downloading the voice tools (the app asked the user first). 202 + the status to poll."""
    try:
        return web.json_response(await in_thread(local_gpu.install), status=202)
    except (ValueError, RuntimeError) as e:
        return err(409, "local_gpu_unavailable", str(e), "Choose Colab, Kaggle or Manual instead.")


@routes.delete(f"/{API}/gpu/local")
async def remove_local_gpu(request: web.Request) -> web.Response:
    try:
        removed = await in_thread(local_gpu.remove)
    except ValueError as e:
        return err(409, "local_gpu_busy", str(e), "Try again when the download has ended.")
    return web.json_response({"removed": removed, **(await in_thread(local_gpu.status))})


@routes.get(f"/{API}/storage")
async def get_storage(request: web.Request) -> web.Response:
    return web.json_response(await in_thread(lambda: _with_store(storage.usage)))


@routes.post(f"/{API}/storage/cleanup")
async def cleanup_storage(request: web.Request) -> web.Response:
    b = await body(request)
    ids = b.get("items")
    cleanable = {k for k in storage.ITEMS if k in ("gpu_downloads", "job_packages", "logs", "thumbnails")}
    if not isinstance(ids, list) or not ids or any(i not in cleanable for i in ids):
        raise service.BadRequest("bad_request", "\"items\" must list what to clean.", f"Choose from: {', '.join(sorted(cleanable))}.")
    return web.json_response(await in_thread(lambda: _with_store(storage.cleanup, ids)))


def _with_store(fn, *args):
    st = Store(persist_events=False)
    try:
        return fn(st, *args)
    finally:
        st.close()


@routes.post(f"/{API}/providers/{{id}}/test")
async def test_provider(request: web.Request) -> web.Response:
    return web.json_response(await in_thread(provsetup.test, request.match_info["id"]))


def _signin_state() -> dict:
    a = colab_account.account()
    return {"state": "signed_in", "account": a["account"]} if a["signed_in"] else {"state": "signed_out"}


@routes.get(f"/{API}/providers/colab/signin")
async def colab_signin_state(request: web.Request) -> web.Response:
    s = provsetup.COLAB_SIGNIN
    if s.proc is not None and s.proc.poll() is None and s.url:
        return web.json_response({"state": "needs_code", "url": s.url})
    return web.json_response(await in_thread(_signin_state))


@routes.delete(f"/{API}/providers/colab/signin")
async def colab_signout(request: web.Request) -> web.Response:
    await in_thread(colab_account.sign_out)
    return web.json_response({"state": "signed_out"})


@routes.post(f"/{API}/providers/colab/signin")
async def colab_signin(request: web.Request) -> web.Response:
    b = await body(request)
    code = b.get("code")
    if code is not None and (not isinstance(code, str) or not code.strip() or len(code) > 2048):
        raise service.BadRequest("bad_request", "\"code\" must be the code Google showed.", "Paste the code again.")
    s = provsetup.COLAB_SIGNIN
    r = await in_thread(s.finish, code) if code else await in_thread(s.begin)
    if r.get("state") == "signed_in":
        colab_account.forget()
        r = {**r, **await in_thread(_signin_state)}
    return web.json_response(r)


def _series(request: web.Request) -> str:
    try:
        return seriesmod.by_id(request.match_info["id"])
    except seriesmod.SeriesNotFound:
        raise service.NotFound("series_not_found", f"There is no series {request.match_info['id']}.",
                               "List the series with GET /v1/series.") from None


def _lib_error(e: voicelib.NotFound) -> service.BadRequest:
    if e.code == "clip_not_found":
        return service.NotFound("clip_not_found", f"There is no clip {e.what} of this character.",
                                "Use a clip id from the character's candidates (GET /v1/series/{id}/voices).")
    return service.NotFound("character_not_found", f"There is no character {e.what!r} in this series.",
                            "Use a name from GET /v1/series/{id}/voices.")


@routes.get(f"/{API}/series")
async def list_series(request: web.Request) -> web.Response:
    return web.json_response({"series": await in_thread(seriesmod.listing)})


@routes.post(f"/{API}/series/guess")
async def guess_series(request: web.Request) -> web.Response:
    b = await body(request)
    f = b.get("file")
    if not isinstance(f, str) or not f.strip():
        raise service.BadRequest("bad_request", "\"file\" must be a video path.",
                                 "Example: {\"file\": \"/Users/me/Videos/Episode 01.mkv\"}.")
    return web.json_response(await in_thread(seriesmod.guess, f))


def _drafts_out(eng: "Engine") -> dict:
    return {"drafts": [{**d, "exists": Path(d["file"]).expanduser().is_file()} for d in eng.store.drafts()]}


@routes.get(f"/{API}/drafts")
async def get_drafts(request: web.Request) -> web.Response:
    """The add-videos list (docs/API.md drafts)."""
    return web.json_response(_drafts_out(request.app[ENGINE]))


@routes.put(f"/{API}/drafts")
async def put_drafts(request: web.Request) -> web.Response:
    eng: Engine = request.app[ENGINE]
    b = await body(request)
    ds = b.get("drafts")
    if not isinstance(ds, list) or not all(isinstance(d, dict) and isinstance(d.get("file"), str) and d["file"]
                                           and isinstance(d.get("choices", {}), dict) for d in ds):
        raise service.BadRequest("bad_request", "\"drafts\" must be a list of {\"file\": …, \"choices\": {…}}.",
                                 "Send the whole add-videos list.")
    eng.store.put_drafts(ds)
    return web.json_response(_drafts_out(eng))


@routes.post(f"/{API}/estimate")
async def estimate_videos(request: web.Request) -> web.Response:
    """The pre-flight estimate of videos before they are added (docs/API.md `POST /v1/estimate`)."""
    b = await body(request)
    vids = b.get("videos")
    if not isinstance(vids, list) or not all(isinstance(v, dict) for v in vids):
        raise service.BadRequest("bad_request", "\"videos\" must be a list of {\"file\": …}.",
                                 "Example: {\"videos\": [{\"file\": \"/Users/me/Videos/Ep 01.mkv\"}]}.")
    gpu = b.get("gpu") if isinstance(b.get("gpu"), str) else None
    return web.json_response(await in_thread(preflight.batch, vids, gpu))


@routes.post(f"/{API}/source")
async def source_info(request: web.Request) -> web.Response:
    """M6b: the video's tracks and how its English is made (docs/API.md)."""
    from . import source  # noqa: PLC0415

    b = await body(request)
    f = b.get("file")
    if not isinstance(f, str) or not f.strip():
        raise service.BadRequest("bad_request", "\"file\" must be a video path.",
                                 "Example: {\"file\": \"/Users/me/Videos/Episode 01.mkv\"}.")
    p = Path(f).expanduser()
    if not p.is_file():
        raise service.BadRequest("video_missing", f"Video not found: {p}", "Check the path; it must be a file on this computer.")
    track, lang, force = b.get("audio_track"), b.get("language"), bool(b.get("force"))
    if track is not None and (not isinstance(track, int) or isinstance(track, bool)):
        raise service.BadRequest("bad_option", "audio_track must be a stream index.", "Use an index from \"audio\".")
    if lang is not None and not (isinstance(lang, str) and re.fullmatch(r"[a-z]{2}", lang)):
        raise service.BadRequest("bad_option", "language must be a two-letter code.", "For example \"ja\" or \"th\".")
    try:
        info = await in_thread(source.probe, p)
    except ValueError as e:
        raise service.BadRequest("not_a_video", str(e), "Pick a video file (mkv, mp4, …).") from e
    if track is not None or lang or force:  # the user's choices on the card: plan again (no new detection)
        info = {**info, "plan": source.plan(info["audio"], info["subtitles"], track, lang, force)}
    info["kodama_job"] = await in_thread(service.tagged_job, p)
    return web.json_response(info)


@routes.patch(f"/{API}/series/{{id}}")
async def patch_series(request: web.Request) -> web.Response:
    name = _series(request)
    b = await body(request)
    if not isinstance(b.get("keep"), bool):
        raise service.BadRequest("bad_request", "Send {\"keep\": true} or {\"keep\": false}.", "keep must be true or false.")
    return web.json_response(await in_thread(seriesmod.keep, seriesmod.sid(name), b["keep"]))


@routes.delete(f"/{API}/series/{{id}}")
async def delete_series(request: web.Request) -> web.Response:
    name = _series(request)
    return web.json_response({"deleted_bytes": await in_thread(voicelib.delete, name)})


def _voices(name: str) -> dict:
    return {"series": {"id": seriesmod.sid(name), "name": name}, "characters": voicelib.voices(name)}


@routes.get(f"/{API}/series/{{id}}/voices")
async def get_voices(request: web.Request) -> web.Response:
    name = _series(request)
    return web.json_response(await in_thread(_voices, name))


@routes.patch(f"/{API}/series/{{id}}/voices")
async def patch_voices(request: web.Request) -> web.Response:
    name = _series(request)
    b = await body(request)
    bad = service.BadRequest("bad_request", "Send one change: {\"rename\": {\"from\", \"to\"}}, "
                             "{\"merge\": {\"from\", \"into\"}} or {\"reference\": {\"character\", \"clips\"}}.",
                             "See docs/API.md, Voice library.")
    keys = [k for k in ("rename", "merge", "reference", "lock") if k in b]
    if len(keys) != 1 or not isinstance(b[keys[0]], dict):
        raise bad
    c = b[keys[0]]
    try:
        if keys[0] == "rename":
            if not isinstance(c.get("from"), str) or not isinstance(c.get("to"), str):
                raise bad
            await in_thread(voicelib.rename, name, c["from"], c["to"], bool(c.get("create")))
        elif keys[0] == "merge":
            if not isinstance(c.get("from"), str) or not isinstance(c.get("into"), str):
                raise bad
            await in_thread(voicelib.merge, name, c["from"], c["into"])
        elif keys[0] == "lock":  # M7e "Keep this voice" / unlock
            if not isinstance(c.get("character"), str) or not isinstance(c.get("locked"), bool):
                raise bad
            await in_thread(voicelib.lock, name, c["character"], c["locked"])
        else:
            if not isinstance(c.get("character"), str) or "clips" not in c:
                raise bad
            await in_thread(voicelib.set_reference, name, c["character"], c["clips"])
    except voicelib.NotFound as e:
        raise _lib_error(e) from None
    except ValueError as e:
        raise service.BadRequest("bad_request", str(e), "See docs/API.md, Voice library.") from None
    return web.json_response(await in_thread(_voices, name))


@routes.get(f"/{API}/series/{{id}}/voices/{{character}}/alternatives")
async def voice_alternatives(request: web.Request) -> web.Response:
    """M7e "I don't like this voice": 2-3 other voices of the character from the series library."""
    name = _series(request)
    ch = request.match_info["character"]
    try:
        alts = await in_thread(voicelib.alternatives, name, ch)
    except voicelib.NotFound as e:
        raise _lib_error(e) from None
    entry = next((v for v in await in_thread(voicelib.voices, name) if v["name"].lower() == ch.lower()
                  or ch.lower() in (a.lower() for a in v["aliases"])), None)
    return web.json_response({"character": entry["name"] if entry else ch, "alternatives": alts,
                              "locked": bool(entry and entry["locked"]),
                              "reference": entry["reference"] if entry else None})


@routes.get(f"/{API}/series/{{id}}/voices/{{character}}/sample")
async def voice_sample(request: web.Request) -> web.Response:
    name = _series(request)
    clips = [c for c in request.query.get("clips", "").split(",") if c.strip()]  # M7e: an alternative's sample
    try:
        if clips:
            y = await in_thread(voicelib.clips_audio, name, request.match_info["character"], clips)
        else:
            y = await in_thread(voicelib.reference_audio, name, request.match_info["character"])
    except voicelib.NotFound as e:
        raise _lib_error(e) from None
    if y is None:
        raise service.NotFound("no_reference", f"{request.match_info['character']} has no voice reference yet.",
                               "Dub more episodes of the series, or pick clips with \"Use a different reference\".")
    return web.Response(body=voicelib.wav_bytes(y, voicelib.REF_SR), content_type="audio/wav")


@routes.get(f"/{API}/series/{{id}}/clips/{{clip}}/audio")
async def clip_audio(request: web.Request) -> web.Response:
    name = _series(request)
    p = await in_thread(voicelib.clip_path, name, request.match_info["clip"])
    if not p or not p.exists():
        raise _lib_error(voicelib.NotFound("clip_not_found", request.match_info["clip"]))
    y = await in_thread(voicelib.load_audio, p, 44100)
    return web.Response(body=voicelib.wav_bytes(y, 44100), content_type="audio/wav")


@routes.get(f"/{API}/series/{{id}}/names")
async def get_series_names(request: web.Request) -> web.Response:
    name = _series(request)
    return web.json_response(await in_thread(seriesmod.series_names, seriesmod.sid(name)))


@routes.patch(f"/{API}/series/{{id}}/names")
async def patch_series_names(request: web.Request) -> web.Response:
    name = _series(request)
    b = await body(request)
    return web.json_response(await in_thread(seriesmod.set_series_names, seriesmod.sid(name), b.get("names")))


STOP: asyncio.Event | None = None  # set by serve(); the shutdown endpoint sets it (no signals: Windows has none)


@routes.post(f"/{API}/shutdown")
async def shutdown(request: web.Request) -> web.Response:
    if STOP is not None:
        asyncio.get_running_loop().call_later(0.2, STOP.set)
    else:
        asyncio.get_running_loop().call_later(0.2, os.kill, os.getpid(), signal.SIGINT)
    return web.json_response({"ok": True, "message": "shutting down"})


@routes.get(f"/{API}/events")
async def events(request: web.Request) -> web.WebSocketResponse:
    eng: Engine = request.app[ENGINE]
    ws = web.WebSocketResponse(heartbeat=30)
    await ws.prepare(request)
    ok = hmac.compare_digest(request.headers.get("Authorization", "").encode(), f"Bearer {eng.token}".encode())
    since = None
    if not ok:  # the token as the first message: {"token": "...", "since": <unix ts, optional>}
        try:
            msg = await ws.receive(timeout=10)
            first = json.loads(msg.data) if msg.type == WSMsgType.TEXT else {}
        except (asyncio.TimeoutError, json.JSONDecodeError, TypeError):
            first = {}
        ok = isinstance(first, dict) and hmac.compare_digest(str(first.get("token", "")).encode(), eng.token.encode())
        since = first.get("since") if isinstance(first, dict) else None
        if not ok:
            await ws.send_json({"type": "error", "job": None, "error": {
                "code": "unauthorized", "message": "Missing or wrong token.",
                "action": "Send {\"token\": \"...\"} as the first message."}})
            await ws.close(code=4401)
            return ws
    q: asyncio.Queue = asyncio.Queue()
    eng.clients.add(q)
    eng.sockets.add(ws)
    try:
        await ws.send_json({"type": "hello", "job": None, "ts": round(time.time(), 3), "api": API})
        if isinstance(since, (int, float)):
            for e in [e for e in eng.store.events(None, 500) if e["ts"] > since]:
                await ws.send_json(public_event(e))
        reader = asyncio.ensure_future(ws.receive())
        while not ws.closed:
            getter = asyncio.ensure_future(q.get())
            done, _ = await asyncio.wait({getter, reader}, return_when=asyncio.FIRST_COMPLETED)
            if reader in done:  # the client closed (or sent something we ignore)
                getter.cancel()
                if reader.result().type in (WSMsgType.CLOSE, WSMsgType.CLOSED, WSMsgType.ERROR, WSMsgType.CLOSING):
                    break
                reader = asyncio.ensure_future(ws.receive())
                continue
            ev = getter.result()
            await ws.send_json(ev)
            if ev.get("type") == "shutdown":
                break
    finally:
        eng.clients.discard(q)
        eng.sockets.discard(ws)
        await ws.close()
    return ws


# ---------------------------------------------------------------------- app + serve
def make_app(engine: Engine) -> web.Application:
    app = web.Application(middlewares=[auth_and_errors], client_max_size=2 * 2**20)
    app[ENGINE] = engine
    app.add_routes(routes)

    async def on_startup(app: web.Application) -> None:
        engine.loop = asyncio.get_running_loop()

        async def cleanup() -> None:  # unused voice libraries (docs/API.md "Automatic cleanup")
            n = 0
            while True:
                try:
                    if n % 360 == 0:
                        gone = await asyncio.get_running_loop().run_in_executor(None, voicelib.cleanup)
                        for g in gone:
                            log.info("voice library of %s deleted: not used for %d days", g, voicelib.UNUSED_DAYS)
                    await asyncio.get_running_loop().run_in_executor(None, engine.auto_resume)
                    await asyncio.get_running_loop().run_in_executor(None, engine.auto_name_speakers)
                    if stale := colab_share.stale_warm():  # a handed-over Colab session nobody took
                        await asyncio.get_running_loop().run_in_executor(
                            None, lambda s=stale: gpus.get("colab").release(None, {"session": s}))
                except Exception:  # noqa: BLE001
                    log.exception("cleanup")
                n += 1
                await asyncio.sleep(60)

        app[CLEANUP] = asyncio.create_task(cleanup())

        async def watch() -> None:  # M8c: keep-awake, wake, internet / disk / battery waits
            while True:
                try:
                    await asyncio.get_running_loop().run_in_executor(None, engine.lifecycle_tick, WATCH_S)
                except Exception:  # noqa: BLE001
                    log.exception("lifecycle")
                await asyncio.sleep(WATCH_S)

        app[WATCH] = asyncio.create_task(watch())

    async def on_shutdown(app: web.Application) -> None:
        if CLEANUP in app:
            app[CLEANUP].cancel()
        if WATCH in app:
            app[WATCH].cancel()
        for q in list(engine.clients):
            q.put_nowait({"type": "shutdown", "job": None, "ts": round(time.time(), 3)})
        await asyncio.sleep(0.2)  # let the handlers send it
        for ws in list(engine.sockets):
            try:
                await asyncio.wait_for(ws.close(code=1001, message=b"engine stopping"), 2)
            except (asyncio.TimeoutError, ConnectionError):
                pass
        await asyncio.get_running_loop().run_in_executor(None, engine.shutdown)

    app.on_startup.append(on_startup)
    app.on_shutdown.append(on_shutdown)
    return app


def state_file() -> Path:
    return app_dir() / "engine.json"


def serve(host: str = "127.0.0.1", port: int = 0) -> None:
    if host not in ("127.0.0.1", "::1", "localhost"):
        raise SystemExit("The engine API only listens on this computer (127.0.0.1).")
    from dotenv import load_dotenv  # noqa: PLC0415

    load_dotenv(DATA_ROOT / ".env")  # LLM keys for the provider status; never sent anywhere by the API
    logging.basicConfig(filename=logs_dir() / "engine.log", level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    token = secrets.token_urlsafe(32)
    engine = Engine(token)
    for j in engine.store.recover_stale():
        log.info("job %s was interrupted while %s: paused", j.id, j.resume_state)
    app = make_app(engine)

    async def main() -> None:
        runner = web.AppRunner(app, handle_signals=True)
        await runner.setup()
        site = web.TCPSite(runner, host, port)
        await site.start()
        real = site._server.sockets[0].getsockname()[1]  # noqa: SLF001 - the random port that was picked
        info = {"api": API, "port": real, "token": token, "pid": os.getpid(), "url": f"http://127.0.0.1:{real}/{API}"}
        sf = state_file()
        fd = os.open(sf, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(info, f)
        print(json.dumps(info), flush=True)
        engine.heal_outputs()
        if again := engine.reattach_remote():
            log.info("re-attached to remote runs of %s", ", ".join(again))
        if (up := engine.start_up())["paused"]:
            log.info("after a stop: %s", up)
        threading.Thread(target=engine.orphans, name="orphans", daemon=True).start()
        global STOP
        stop = STOP = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, stop.set)
            except NotImplementedError:  # Windows: plain handlers (Ctrl-C; the app uses /v1/shutdown)
                signal.signal(sig, lambda *_: loop.call_soon_threadsafe(stop.set))
        await stop.wait()
        print(json.dumps({"event": "stopping"}), flush=True)
        await runner.cleanup()  # on_shutdown: pauses local steps, leaves remote runs going
        try:
            if json.loads(sf.read_text()).get("pid") == os.getpid():
                sf.unlink()
        except (OSError, json.JSONDecodeError):
            pass
        print(json.dumps({"event": "stopped"}), flush=True)

    asyncio.run(main())

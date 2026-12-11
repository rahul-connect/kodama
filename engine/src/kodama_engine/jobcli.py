"""`uv run job ...`: create and drive jobs through the job store (milestone M1).

  job create <video>... [--start 13:30 --duration 80] [--gpu manual] [--output-dir DIR] [--no-evaluate]
  job list | status <id> | estimate <id>
  job start <id> [--gpu manual|colab|kaggle]   prepare, then the GPU provider: manual exports the
                                    job zip; colab/kaggle run it remotely and import the results
                                    (start again after a disconnect: it re-attaches / resumes)
  job import-results <id> <zip>     after the notebook: assemble (+ evaluate)
  job collect <id>                  remote GPU: check the run once; import its results if finished
  job attach <id> <owner/kernel>    link a waiting job to a Kaggle run started elsewhere (--gpu colab: a session)
  job pause | resume | cancel <id>
  job usage                         LLM requests today, GPU hours this week/month

Ids can be shortened to any unique prefix. Add --json to list/status/estimate/usage for
machine-readable output (the same objects docs/API.md describes).
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from .core import preflight, service
from .core.events import BUS, Event
from .core.runner import Runner
from .core.states import InvalidTransition
from .core.store import Job, Store
from .core.usage import Meter, limits
from .providers import gpu as gpus


def _line(j: Job) -> str:
    p = j.progress
    prog = f"{p.get('chunk')}/{p.get('chunks')} chunks" if p.get("chunks") else ""
    err = f"  ! {j.error['message']}" if j.error else ""
    return f"{j.id}  {j.state.value:<12} {Path(j.file).name[:44]:<44} {j.gpu_provider:<7} {prog}{err}"


def _print_event(ev: Event) -> None:
    d = ev.to_dict()
    if ev.type == "state":
        print(f"[{ev.job}] {d.get('previous') or '-'} -> {d['state']}" + (f"  ({d['note']})" if d.get("note") else ""))
    elif ev.type == "warning":
        print(f"[{ev.job}] warning: {d['message']}")


def main() -> None:
    ap = argparse.ArgumentParser(prog="job", description="Create and drive dub jobs (local job store).")
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("create", help="new job(s) from video files")
    c.add_argument("files", nargs="+")
    c.add_argument("--start", help="clip start (default: the whole video)")
    c.add_argument("--duration", type=float)
    c.add_argument("--keep-original", action="append", default=[], metavar="MM:SS-MM:SS")
    c.add_argument("--sub-track", type=int)
    c.add_argument("--subs")
    c.add_argument("--gpu", default="manual", choices=list(gpus.PROVIDERS))
    c.add_argument("--gpu-type", default=preflight.DEFAULT_GPU, help="for the estimate (default %(default)s)")
    c.add_argument("--output-dir", help="also copy the result there as '<name> [EN dub].mkv'")
    c.add_argument("--no-evaluate", action="store_true", help="skip the evaluator after assembling")
    for name in ("list", "usage"):
        s = sub.add_parser(name)
        s.add_argument("--json", action="store_true")
    for name in ("status", "estimate"):
        s = sub.add_parser(name)
        s.add_argument("id")
        s.add_argument("--json", action="store_true")
    s = sub.add_parser("start")
    s.add_argument("id")
    s.add_argument("--gpu", choices=list(gpus.PROVIDERS))
    for name in ("pause", "resume", "cancel"):
        sub.add_parser(name).add_argument("id")
    s = sub.add_parser("collect", help="check a remote GPU run once; import its results when it has finished")
    s.add_argument("id")
    s = sub.add_parser("attach", help="link a waiting job to a remote run started elsewhere")
    s.add_argument("id")
    s.add_argument("run", help="kaggle: <owner>/<kernel>; colab: the session name")
    s.add_argument("--gpu", default="kaggle", choices=["kaggle", "colab"])
    s = sub.add_parser("import-results")
    s.add_argument("id")
    s.add_argument("zip", type=Path)
    a = ap.parse_args()

    store = Store()
    BUS.subscribe(_print_event)
    for j in store.recover_stale():
        print(f"{j.id} was interrupted while {j.resume_state.value}: paused. `uv run job resume {j.id}` continues it.")
    try:
        run(a, store)
    except (KeyError, InvalidTransition) as e:
        sys.exit(str(e).strip("'\""))
    except gpus.GPUProviderError as e:
        sys.exit(f"{e.err.message}\n  -> {e.err.action}")


def run(a: argparse.Namespace, store: Store) -> None:
    runner = Runner(store)
    if a.cmd == "create":
        for f in a.files:
            try:
                j = service.create_job(store, f, start=a.start, duration_s=a.duration, keep_original=a.keep_original,
                                       sub_track=a.sub_track, subs=a.subs, gpu=a.gpu, gpu_type=a.gpu_type,
                                       output_dir=a.output_dir, evaluate=not a.no_evaluate)
            except service.BadRequest as e:
                sys.exit(e.message.replace("start needs duration.", "--start needs --duration"))
            print(f"created {j.id}  ({j.clip_id})  -> `uv run job estimate {j.id}`, then `uv run job start {j.id}`")
    elif a.cmd == "list":
        jobs = store.list()
        if a.json:
            print(json.dumps({"jobs": [j.to_dict() for j in jobs]}, indent=1))
        else:
            print("\n".join(_line(j) for j in jobs) or "no jobs yet: `uv run job create <video>`")
    elif a.cmd == "status":
        j = store.find(a.id)
        if a.json:
            print(json.dumps({**j.to_dict(), "history": store.history(j.id), "events": store.events(j.id, 20)}, indent=1))
            return
        print(_line(j))
        for k in ("file", "clip_id", "output", "output_dir"):
            if getattr(j, k):
                print(f"  {k}: {getattr(j, k)}")
        if (h := j.progress.get("remote")):
            print(f"  remote: {h.get('provider')} {h.get('kernel') or h.get('session')}  "
                  f"{'imported' if h.get('closed') else (h.get('kaggle_status') or h.get('remote_state'))}"
                  + (f", chunk {h.get('chunk')}/{h['chunks']}" if h.get("chunks") else "")
                  + ("" if h.get("closed") else f"   (`uv run job collect {j.id}` checks it now)"))
        if j.error:
            print(f"  error: {j.error['message']}\n  what to do: {j.error['action']}")
        print("  history: " + " -> ".join(h["to_state"] for h in store.history(j.id)))
        for e in store.events(j.id, 8):
            if e["type"] in ("progress", "warning", "error"):
                print(f"  {e['type']}: " + json.dumps({k: v for k, v in e.items() if k not in ('type', 'job', 'ts')})[:160])
    elif a.cmd == "estimate":
        est = preflight.estimate(store.find(a.id))
        if a.json:
            print(json.dumps(est.to_dict(), indent=1))
            return
        print(f"{est.job}: {est.video_s / 60:.1f} min of video, {est.dubbed_lines} of {est.lines} lines dubbed, "
              f"{est.speech_s / 60:.1f} min of speech{'' if est.prepared else ' (rough: not prepared)'}")
        print(f"  GPU: ~{est.gpu_minutes:.0f} min on {est.gpu} ({est.speed_source})"
              + ("" if est.gpu_hours_left is None else f"; {est.gpu_hours_left:.1f} h left this week"))
        print(f"  LLM: {est.llm_requests} more request(s) expected"
              + (f" ({est.llm_requests_done} already made by prepare)" if est.llm_requests_done else "")
              + ("" if est.llm_requests_left is None else f"; {est.llm_requests_left} left today"))
        print(f"  => {est.summary}")
        for n in est.notes:
            print(f"  note: {n}")
    elif a.cmd == "start":
        j = store.find(a.id)
        try:
            j = service.ready_to_start(store, j, a.gpu)
        except InvalidTransition:
            sys.exit(f"{j.id} is {j.state.value}: nothing to start (pause/resume/import-results instead).")
        runner.run(j.id)
    elif a.cmd == "pause":
        store.pause(store.find(a.id).id)
    elif a.cmd == "resume":
        j = store.resume(store.find(a.id).id)
        runner.run(j.id)
    elif a.cmd == "cancel":
        store.cancel(store.find(a.id).id)
    elif a.cmd == "collect":
        j, msg = runner.collect(store.find(a.id).id)
        print(f"{j.id}: {msg}" + (f"  -> {j.output}" if j.output else ""))
    elif a.cmd == "attach":
        j = runner.attach(store.find(a.id).id, a.gpu, a.run)
        print(f"{j.id} is linked to {a.gpu} run {a.run}: `uv run job collect {j.id}` checks it and imports its results "
              f"when it has finished (`uv run job start {j.id}` waits for it).")
    elif a.cmd == "import-results":
        runner.import_results(store.find(a.id).id, a.zip.expanduser())
    elif a.cmd == "usage":
        m, lim = Meter(store.path), limits()
        from .providers.llm import default  # noqa: PLC0415

        llm = default().status(m)
        gpu = {p: {"week_h": round(m.gpu_hours(p, "week"), 2), "month_h": round(m.gpu_hours(p, "month"), 2),
                   "quota": m.quota(p), "quota_used": round(m.gpu_used(p), 2),
                   "quota_left": None if m.gpu_left(p) is None else round(m.gpu_left(p), 2)} for p in gpus.PROVIDERS}
        if a.json:
            print(json.dumps({"llm_today": llm, "gpu": gpu}, indent=1))
            return
        print("LLM requests today (UTC):")
        for p in llm:
            print(f"  {p['id']:<34} {p['requests_today']:>4} / {p['limit_per_day']}  {p.get('status', '')}")
        print("GPU hours (this week / this month) and quota:")
        for p, g in gpu.items():
            share = lim["gpu_shares_quota"].get(p)
            print(f"  {p:<14} {g['week_h']:>6.2f} / {g['month_h']:>6.2f} h   {m.quota_text(p)}"
                  + (f"  (shared with {share})" if share else ""))
        from .core.appdata import app_dir  # noqa: PLC0415

        print(f"Limits: {app_dir() / 'limits.json'} (edit to match your accounts)")


if __name__ == "__main__":
    main()

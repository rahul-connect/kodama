"""M7d: one GPU run on this computer (provider `local`), the local twin of colab/remote_job.sh.

    python -m kodama_engine.local_run <job.zip> <out dir> <run dir>

Unpacks the job into <run dir>/job, runs colab_worker.py with the voice tools of `core.local_gpu`
(device cuda or mps from $KODAMA_DEVICE), keeps its progress cache in <run dir>/results/<clip> (a later run
resumes from it) and writes <out dir>/remote_state = setup | dubbing | done | failed <reason>, the same
protocol the runner follows for Colab and Kaggle. $KODAMA_LOCAL_WORKER (tests): a JSON command run as
<cmd> <job.zip> <out dir> instead of the real worker.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import zipfile
from pathlib import Path


def state(out: Path, s: str) -> None:
    (out / "remote_state").write_text(s + "\n")
    print(f"== remote_state: {s}", flush=True)


def main(argv: list[str]) -> int:
    job_zip, out, run = Path(argv[0]), Path(argv[1]), Path(argv[2])
    out.mkdir(parents=True, exist_ok=True)
    state(out, "setup")
    fake = os.environ.get("KODAMA_LOCAL_WORKER")
    if fake:
        state(out, "dubbing")
        rc = subprocess.call([*json.loads(fake), str(job_zip), str(out)])
        state(out, "done" if rc == 0 and list(out.glob("*_results.zip")) else f"failed worker exit {rc}")
        return rc
    from .core import local_gpu  # noqa: PLC0415

    with zipfile.ZipFile(job_zip) as z:
        z.extractall(run)
    job = run / "job"
    meta = json.loads((job / "lines.json").read_text())
    res = run / "results" / meta["clip_id"]
    res.mkdir(parents=True, exist_ok=True)
    tts = local_gpu.root() / "index-tts"
    state(out, "dubbing")
    rc = subprocess.call([str(local_gpu.python()), "-u", str(job / "colab_worker.py"), "--job", str(job),
                          "--indextts-dir", str(tts), "--results", str(res), "--zip-out", str(out),
                          "--sep-model-dir", str(local_gpu.root() / "sep-models"), "--sep-cli", local_gpu.sep_cli()],
                         cwd=tts, env=local_gpu.worker_env())
    if rc == 0 and (out / f"{meta['clip_id']}_results.zip").exists():
        state(out, "done")
        return 0
    subprocess.call([str(local_gpu.python()), str(job / "pack_results.py"), "--results", str(res), "--out", str(out)],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)  # keep what is finished
    state(out, f"failed worker exit {rc}")
    return rc or 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

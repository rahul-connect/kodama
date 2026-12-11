"""Manual smoke test of Colab uploads / downloads against a REAL Colab runtime (CPU only: no GPU).

    uv run python engine/tools/colab_transfer_smoke.py            # 60 MB
    uv run python engine/tools/colab_transfer_smoke.py --mb 20

It opens a CPU runtime (session "kodama-smoke"), uploads a random file with the engine's own
`ColabGPU.upload` (Jupyter chunk protocol, 8 MB chunks, size + SHA-256 checked on the runtime), downloads it back
with `ColabGPU.download` (HTTP ranges, checked), compares size and SHA-256 here, and ALWAYS stops the runtime
at the end (also on Ctrl-C or an error). Needs the Colab CLI signed in (`colab sessions` once). Not part of
`pytest`: it uses your Colab account. A CPU runtime needs no GPU; Colab may count a very small amount of
usage while it runs (a few minutes).
"""
from __future__ import annotations

import argparse
import hashlib
import os
import sys
import tempfile
import time
from pathlib import Path

from kodama_engine.providers.remote import ColabGPU

SESSION = "kodama-smoke"


def sha(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    return h.hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mb", type=int, default=60)
    args = ap.parse_args()
    if os.environ.get("KODAMA_NO_REMOTE_TOOLS"):
        print("KODAMA_NO_REMOTE_TOOLS is set: this smoke test needs the real Colab CLI.")
        return 2
    g = ColabGPU()
    with tempfile.TemporaryDirectory(prefix="kodama_smoke_") as td:
        src, back = Path(td) / "smoke.bin", Path(td) / "back.bin"
        src.write_bytes(os.urandom(args.mb * 1024 * 1024))
        print(f"local file: {src.stat().st_size / 1e6:.1f} MB, sha256 {sha(src)[:16]}…")
        t0 = time.time()
        g.colab("stop", "-s", SESSION, timeout=120)  # a leftover of an earlier run
        code, out = g.colab("new", "-s", SESSION, timeout=600)  # no --gpu: a CPU runtime
        if code:
            print("could not open a CPU runtime:\n" + out[-800:])
            return 1
        try:
            print(f"CPU runtime ready in {time.time() - t0:.0f} s")
            remote = "/content/smoke/j_smoke_job.zip"  # a sub-folder that does not exist yet: made by the upload
            t = time.time()
            g.upload(SESSION, src, remote, "uploading the smoke file")
            print(f"upload: OK in {time.time() - t:.0f} s (checked on the runtime: size + SHA-256)")
            t = time.time()
            ok = g.download(SESSION, remote, back)
            print(f"download: {'OK' if ok else 'FAILED'} in {time.time() - t:.0f} s")
            same = ok and back.stat().st_size == src.stat().st_size and sha(back) == sha(src)
            print("intact:", "yes (same size and SHA-256)" if same else "NO")
            return 0 if same else 1
        finally:
            code, _ = g.colab("stop", "-s", SESSION, timeout=300)
            print("runtime stopped" if code == 0 else "could not stop the runtime: run `colab stop -s kodama-smoke`")


if __name__ == "__main__":
    sys.exit(main())

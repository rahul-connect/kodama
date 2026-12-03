"""`uv run remix --cache <folder>` — re-mix a dub on the Mac (no GPU) from a Colab results
cache: the generated lines and separated stems are reused, only the mix is redone.

The cache is the Drive folder My Drive/anime-dub/cache/<clip>/ (download it whole). It
needs lines/, separation/, voicebank.json and the chunk files. Then `uv run assemble`."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

from .paths import COLAB_DIR, DATA_ROOT
from .clips import clip_dir


def main() -> None:
    ap = argparse.ArgumentParser(prog="remix", description=__doc__.split("\n\n")[0])
    ap.add_argument("--cache", type=Path, required=True, help="downloaded Colab results cache of the clip")
    ap.add_argument("--clip", default=None, help="clip id (default: the cache folder's name)")
    ap.add_argument("--job", type=Path, default=None,
                    help="job the lines were generated from (default: work/clips/<clip>/job_v2 if present, else job)")
    args = ap.parse_args()
    cache = args.cache.expanduser().resolve()
    cid = args.clip or cache.name
    job = args.job or next((p for p in (clip_dir(cid) / "job_v2", clip_dir(cid) / "job") if p.exists()),
                           clip_dir(cid) / "job")
    print(f"Job: {job}")
    missing = [p for p in ("lines", "separation", "separation/meta.json") if not (cache / p).exists()]
    if missing or not (job / "lines.json").exists():
        sys.exit(f"Not usable: missing {missing or [str(job / 'lines.json')]}. Download the whole Drive folder "
                 f"My Drive/anime-dub/cache/{cid}/ and run `uv run prepare` for the clip first.")
    # the worker scripts of this project (not the copies inside an older job zip)
    for f in (COLAB_DIR).glob("*.py"):
        shutil.copy2(f, job / f.name)
    out = DATA_ROOT / "output" / "remix"  # never overwrite the results downloaded from Colab
    out.mkdir(parents=True, exist_ok=True)
    r = subprocess.run([sys.executable, "-u", str(job / "colab_worker.py"), "--job", str(job), "--results", str(cache),
                        "--zip-out", str(out), "--remix-only", "--py", sys.executable, "--sep-cli", "/nonexistent"])
    if r.returncode:
        sys.exit("Re-mix failed (see above). If a line is missing, it has to be generated on Colab.")
    print(f"\nNow: uv run assemble --results {out / (cid + '_results.zip')}")


if __name__ == "__main__":
    main()

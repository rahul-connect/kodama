"""Pack finished (or partial) results for the Mac. Stdlib only; safe to run while the
worker is still working: the worker replaces report.json atomically after each chunk and
only chunks listed there are packed.

    python pack_results.py --results <results dir> --out <zip or directory>
"""

from __future__ import annotations

import argparse
import json
import zipfile
from pathlib import Path


def pack(res: Path, out: Path) -> Path | None:
    rp = res / "report.json"
    if not rp.exists():
        return None
    raw = rp.read_bytes()
    report = json.loads(raw)
    if not report.get("chunks"):
        return None
    if out.suffix != ".zip":
        out.mkdir(parents=True, exist_ok=True)
        out = out / f"{report['clip_id']}{'_partial' if report.get('partial') else ''}_results.zip"
    tmp = out.with_suffix(".tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_STORED) as zf:  # FLAC does not compress further
        zf.writestr("results/report.json", raw, compress_type=zipfile.ZIP_DEFLATED)
        for c in report["chunks"]:
            zf.write(res / "chunks" / c["mix"], f"results/chunks/{c['mix']}")
        if (res / "vocals.flac").exists():
            zf.write(res / "vocals.flac", "results/vocals.flac")
        for f in sorted((res / "library").glob("*.flac")) if (res / "library").exists() else []:
            zf.write(f, f"results/library/{f.name}")  # clean lines for the series' voice library (M6)
        for sub in ("voices", "names_test", "tts_bench"):
            for f in sorted((res / sub).glob("*.wav")) if (res / sub).exists() else []:
                zf.write(f, f"results/{sub}/{f.name}", compress_type=zipfile.ZIP_DEFLATED)
        if not report.get("full"):
            for f in sorted((res / "lines").glob("*.wav")):
                zf.write(f, f"results/lines/{f.name}", compress_type=zipfile.ZIP_DEFLATED)
    tmp.replace(out)
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    a = ap.parse_args()
    p = pack(a.results, a.out)
    print(p if p else "nothing finished yet")

"""Whisper server for the name and stammer checks (Colab's system Python, CUDA torch;
`pip install openai-whisper` in the notebook).

    python asr.py --serve [--model turbo]
stdin:  one JSON list per line  [{"id": "7", "path": "/content/.../7.wav"}, ...]
stdout: lines starting with @@ + JSON: first {device, model, ...}, then {"text": {id: str}}

No initial prompt with the names: we want to know what a listener actually hears.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--serve", action="store_true")
    ap.add_argument("--model", default="turbo")
    args = ap.parse_args()

    import torch  # noqa: PLC0415
    import whisper  # noqa: PLC0415

    say = lambda d: print("@@" + json.dumps(d), flush=True)  # noqa: E731
    t = time.time()
    root = os.path.expanduser("~/.cache/whisper")
    url = whisper._MODELS.get(args.model)
    # time a download apart from loading; skip when setup already fetched it (load_model
    # checks the file's hash anyway, so checking here too would read 1.5 GB twice)
    if url and not os.path.exists(os.path.join(root, os.path.basename(url))):
        whisper._download(url, root, False)
    download_s, t = time.time() - t, time.time()
    dev = "cuda" if torch.cuda.is_available() else "cpu"
    model = whisper.load_model(args.model, device=dev)
    say({"device": f"GPU {torch.cuda.get_device_name(0)}" if dev == "cuda" else "CPU", "model": args.model,
         "download_seconds": round(download_s, 1), "load_seconds": round(time.time() - t, 1)})
    for line in sys.stdin:
        out = {}
        for it in json.loads(line):
            r = model.transcribe(it["path"], language="en", fp16=dev == "cuda", condition_on_previous_text=False,
                                 temperature=0.0)
            out[it["id"]] = r["text"].strip()
        say({"text": out})


if __name__ == "__main__":
    main()

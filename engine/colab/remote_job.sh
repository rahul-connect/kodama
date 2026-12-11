#!/usr/bin/env bash
# Run one job on a remote GPU without the notebook (milestone M2: Colab CLI and Kaggle).
#
#   bash remote_job.sh <job.zip | job dir> <out dir> [worker args...]
#
# Unpacks the job to /content/job, runs setup_runtime.sh, then colab_worker.py with its
# progress cache in $RESULTS_ROOT/<clip> (default /content/results_cache) (resumable: an existing cache is reused,
# e.g. one the Mac uploaded again as <out dir>/../cache.tgz after a lost VM).
# The results zip goes to <out dir>/<clip>_results.zip.
#
# State for whoever polls: <out dir>/remote_state = setup | dubbing | done | failed <reason>.
# Keys: GEMINI_API_KEY / GROQ_API_KEY are read from /content/.kodama_keys if that file exists
# (uploaded on its own by the Mac, never part of the job zip) and the file is deleted at once.
set -uo pipefail
SRC=$1; OUT=$2; shift 2
mkdir -p /content "$OUT"
STATE="$OUT/remote_state"
cd /content
state() { echo "$*" > "$STATE"; echo "== remote_state: $*"; }

KEYS=/content/.kodama_keys
if [ -f "$KEYS" ]; then  # read now, before anything else can see the file; never echoed
  GEMINI_API_KEY=$(sed -n 's/^GEMINI_API_KEY=//p' "$KEYS"); GROQ_API_KEY=$(sed -n 's/^GROQ_API_KEY=//p' "$KEYS")
  rm -f "$KEYS"
fi

if [ -f "$SRC" ]; then
  rm -rf /content/job && python3 -c "import zipfile, sys; zipfile.ZipFile(sys.argv[1]).extractall('/content')" "$SRC"
elif [ -d "$SRC" ] && [ "$(cd "$SRC" && pwd)" != /content/job ]; then
  rm -rf /content/job && cp -r "$SRC" /content/job
fi
[ -f /content/job/lines.json ] || { state "failed job_missing"; exit 2; }
CLIP=$(python3 -c "import json; print(json.load(open('/content/job/lines.json'))['clip_id'])")
ROOT=${RESULTS_ROOT:-/content/results_cache}   # Kaggle: inside /kaggle/working, so a lost run keeps it
RES=$ROOT/$CLIP
mkdir -p "$RES"
for c in "$OUT/../cache.tgz" /content/cache.tgz; do  # a progress cache saved from an earlier (lost) VM
  if [ -f "$c" ] && [ ! -f "$RES/report.json" ]; then
    X=$(mktemp -d "$ROOT/.x.XXXX")
    # one folder inside (named by the clip / job id it was saved under): it becomes this run's cache, whatever its name
    if tar xzf "$c" -C "$X" && [ "$(ls "$X" | wc -l)" = 1 ]; then
      rm -rf "$RES" && mv "$X/$(ls "$X")" "$RES" && echo "resuming from the saved progress cache $(basename "$c")"
    fi
    rm -rf "$X"
    break
  fi
done

# install only what this run needs: a re-dub whose separation is in the cache needs no audio-separator
if python3 - "$RES" <<'PY'
import hashlib, json, os, sys
res = sys.argv[1]
m = os.path.join(res, "separation", "meta.json")
if not (os.path.exists(m) and os.path.exists(os.path.join(res, "vocals.flac"))):
    sys.exit(1)
h = hashlib.sha1()
with open("/content/job/clip_audio.flac", "rb") as f:
    for b in iter(lambda: f.read(1 << 20), b""):
        h.update(b)
sys.exit(0 if json.load(open(m)).get("audio") == h.hexdigest()[:16] else 1)
PY
then
  export SETUP_SKIP_SEPARATOR=1
  echo "the separation is in the cache: no audio-separator needed for this run"
fi

state setup
( unset GEMINI_API_KEY GROQ_API_KEY; bash /content/job/setup_runtime.sh ) || { state "failed setup"; exit 3; }

state dubbing
export GEMINI_API_KEY="${GEMINI_API_KEY:-}" GROQ_API_KEY="${GROQ_API_KEY:-}"
[ -z "$GEMINI_API_KEY" ] && unset GEMINI_API_KEY
[ -z "$GROQ_API_KEY" ] && unset GROQ_API_KEY
cd /content/index-tts
PYTHONPATH=/content/index-tts /content/index-tts/.venv/bin/python -u /content/job/colab_worker.py --job /content/job \
  --indextts-dir /content/index-tts --results "$RES" --zip-out "$OUT" --sep-model-dir /content/sep-models \
  --sep-cli "$(command -v audio-separator)" "$@"
rc=$?
unset GEMINI_API_KEY GROQ_API_KEY
if [ $rc = 0 ] && [ -f "$OUT/${CLIP}_results.zip" ]; then
  state done
else
  # keep what is finished: a partial results zip, and the cache for a later resume
  python3 /content/job/pack_results.py --results "$RES" --out "$OUT" >/dev/null 2>&1 || true
  state "failed worker exit $rc"
  exit 4
fi

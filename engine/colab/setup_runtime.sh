#!/usr/bin/env bash
# Colab setup: IndexTTS2 (own venv) + weights, audio-separator + Whisper (system python),
# separation / Whisper / speaker weights.
#
# Fast without Drive:
#  - independent parts run in parallel: the IndexTTS2 weights and the speaker model download
#    while the IndexTTS2 venv builds; audio-separator + Whisper install at the same time;
#  - Colab's preinstalled torch/CUDA is reused: always for audio-separator/Whisper (pinned so pip
#    never replaces it), and for the IndexTTS2 venv too when Colab's python/torch match what
#    IndexTTS2 pins (python 3.10/3.11 + torch 2.8); otherwise the venv gets its own torch;
#  - every file is downloaded once (Whisper: setup only; htdemucs only if the worker needs it).
# Optional Drive cache: RUNTIME_CACHE_MODE=weights|full (default off) with RUNTIME_CACHE=<dir>.
# Prints the time of every part. Idempotent: re-running in the same session is fast.
set -uo pipefail
export UV_LINK_MODE=copy
unset GEMINI_API_KEY GROQ_API_KEY   # only the worker needs them
JOB=/content/job
RC="python3 $JOB/runtime_cache.py"
MODE=${RUNTIME_CACHE_MODE:-off}; [ -z "${RUNTIME_CACHE:-}" ] && MODE=off
FORMAT=2                       # bump when what goes into a cache part changes
TTS=/content/index-tts
CKPT=/content/indextts-checkpoints   # IndexTTS-2 weights (+ hf_cache helpers); TTS/checkpoints_2 links here
LOGS=/content/setup_logs
T0=$SECONDS
mkdir -p $LOGS /content/sep-models
rm -f /content/setup_parts.txt /content/downloads.json /content/setup.json
key() { echo -n "$*" | sha1sum | cut -c1-12; }
# part <name> <how> <cmd...>: run, time, log to $LOGS/<name>.log; "how" says where it came from
part() {
  local n="$1" how="$2" t=$SECONDS; shift 2
  if "$@" > "$LOGS/$n.log" 2>&1; then echo "$n $((SECONDS - t)) $how" >> /content/setup_parts.txt
  else echo "$n $((SECONDS - t)) FAILED" >> /content/setup_parts.txt; echo "!! $n failed:"; tail -20 "$LOGS/$n.log"; return 1; fi
}
skip() { echo "$1 0 $2" >> /content/setup_parts.txt; }
cd /content
# weights downloaded by an older setup in this session: move them, don't download them again
[ -d $TTS/checkpoints_2 ] && [ ! -L $TTS/checkpoints_2 ] && [ ! -e $CKPT ] && mv $TTS/checkpoints_2 $CKPT

command -v uv >/dev/null && skip uv "preinstalled" || part uv "pip" pip install -q uv
SYSPY=$(command -v python3)
read -r PYV TORCHV < <(python3 -c "import sys, torch; print(f'{sys.version_info[0]}.{sys.version_info[1]}', torch.__version__)")
echo "Colab: python $PYV, torch $TORCHV | runtime cache: $MODE"

# ---------------------------------------------------------------- weights (optional Drive cache)
w_ok() { [ -f $CKPT/config.yaml ] && [ -f /content/sep-models/model_bs_roformer_ep_317_sdr_12.9755.ckpt ] \
         && ls /root/.cache/whisper/*turbo*.pt >/dev/null 2>&1 && [ -f /root/.cache/dubpoc/models/voxceleb_resnet34_LM.onnx ]; }
W_PATHS="$CKPT /content/sep-models /root/.cache/whisper /root/.cache/dubpoc/models"
if [ "$MODE" != off ]; then
  HFREV=$(python3 -c "from huggingface_hub import HfApi; print(HfApi().model_info('IndexTeam/IndexTTS-2').sha[:12])" 2>/dev/null || echo unknown)
  K_W=$(key "weights $FORMAT $HFREV bs_roformer_ep_317 whisper-turbo wespeaker-voxceleb-resnet34-LM")
  w_ok || part weights_restore "Drive cache" $RC restore weights "$K_W" $CKPT || true
fi

# ---------------------------------------------------------------- start downloads that need nothing else
PIDS=()
if [ ! -f $CKPT/config.yaml ]; then
  part indextts2_weights "download" python3 -c "from huggingface_hub import snapshot_download as s; s('IndexTeam/IndexTTS-2', local_dir='$CKPT')" &
  PIDS+=($!)
fi
[ -f /root/.cache/dubpoc/models/voxceleb_resnet34_LM.onnx ] && skip speaker_model "already here" || {
  part speaker_model "download" python3 -c "import sys; sys.path.insert(0, '$JOB'); import speaker_embed as s; s.model_path()" & PIDS+=($!); }

# ---------------------------------------------------------------- system packages (in parallel with the venv)
# audio-separator[gpu] + Whisper into Colab's python, keeping Colab's torch (constraint file)
sys_ok() { python3 -c "import audio_separator, whisper, onnxruntime as o, sys; sys.exit('CUDAExecutionProvider' not in o.get_available_providers())" 2>/dev/null; }
sysdeps() {
  python3 -c "import importlib.metadata as m
for p in ('torch', 'torchaudio', 'torchvision'):
    try: print(f'{p}=={m.version(p)}')
    except m.PackageNotFoundError: pass" > /content/torch_pin.txt
  pip uninstall -y -q onnxruntime 2>/dev/null || true   # the CPU build would shadow onnxruntime-gpu
  pip install -q -c /content/torch_pin.txt "audio-separator[gpu]" openai-whisper && sys_ok
}
after_sysdeps() {  # weights that need audio-separator / whisper
  [ -f /content/sep-models/model_bs_roformer_ep_317_sdr_12.9755.ckpt ] && skip separation_model "already here" || \
    part separation_model "download" audio-separator --download_model_only --model_filename model_bs_roformer_ep_317_sdr_12.9755.ckpt --model_file_dir /content/sep-models
  ls /root/.cache/whisper/*turbo*.pt >/dev/null 2>&1 && skip whisper_turbo "already here" || \
    part whisper_turbo "download" python3 -c "import whisper, os; whisper._download(whisper._MODELS['turbo'], os.path.expanduser('~/.cache/whisper'), False)"
}
K_SYS=$(key "sysdeps $FORMAT $PYV $TORCHV audio-separator[gpu] openai-whisper")
SYS_SAVE=0
if sys_ok; then
  skip sysdeps "already here"; after_sysdeps & PIDS+=($!)
elif [ "$MODE" = full ] && part sysdeps_restore "Drive cache" $RC pip-restore sysdeps "$K_SYS" && sys_ok; then
  after_sysdeps & PIDS+=($!)
else
  $RC pip-before
  SYS_SAVE=1
  { part sysdeps "pip (Colab torch kept)" sysdeps && after_sysdeps; } & PIDS+=($!)
fi

# ---------------------------------------------------------------- IndexTTS2 venv
tts_ok() { [ -f $TTS/.venv/.dubpoc_ok ] && $TTS/.venv/bin/python -c "import torch, indextts; assert torch.cuda.is_available()" 2>/dev/null; }
REUSE=0
[[ "$PYV" =~ ^3\.1[01]$ && "$TORCHV" == 2.8.* ]] && REUSE=1
REV=""
if [ "$MODE" = full ]; then
  REV=$(git ls-remote https://github.com/index-tts/index-tts.git HEAD 2>/dev/null | cut -c1-12)
  K_ENV=$(key "env $FORMAT ${REV:-unknown} $PYV $TORCHV $REUSE")
fi
venv_reuse() {  # Colab's torch/CUDA via system site-packages; everything else from IndexTTS2's lock
  local skip_pk; skip_pk=$(grep -oE '^name = "(torch|torchaudio|torchvision|triton|nvidia-[a-z0-9-]+)"' uv.lock | cut -d'"' -f2 | sort -u | sed 's/^/--no-install-package /')
  uv venv -q --python "$SYSPY" --system-site-packages .venv && UV_PYTHON="$SYSPY" uv sync $skip_pk
}
install_tts() {
  rm -rf $TTS && git clone -q --depth 1 https://github.com/index-tts/index-tts.git $TTS && cd $TTS || return 1
  if [ $REUSE = 1 ] && part indextts_env "uv sync, Colab torch $TORCHV reused" venv_reuse && touch .venv/.dubpoc_ok && tts_ok; then
    return 0
  fi
  [ $REUSE = 1 ] && echo "Reusing Colab's torch did not work; installing IndexTTS2's own torch."
  rm -rf .venv
  part indextts_env "uv sync (own torch 2.8: Colab has python $PYV / torch $TORCHV)" uv sync && touch .venv/.dubpoc_ok
}
TTS_SAVE=0
if tts_ok; then
  skip indextts_env "already here"
elif [ "$MODE" = full ] && [ -n "$REV" ] && part indextts_env_restore "Drive cache" $RC restore env "$K_ENV" $TTS && tts_ok; then
  :
else
  ( install_tts ) || { echo "IndexTTS2 install FAILED (logs: $LOGS)"; exit 1; }
  TTS_SAVE=1
fi

# ---------------------------------------------------------------- wait, then the helper weights (need the venv + checkpoints)
FAIL=0
for p in "${PIDS[@]}"; do wait "$p" || FAIL=1; done
ln -sfn $CKPT $TTS/checkpoints_2
if [ -d $CKPT/hf_cache ] && [ -n "$(ls -A $CKPT/hf_cache 2>/dev/null)" ]; then skip indextts2_helper_weights "already here"
else (cd $TTS && part indextts2_helper_weights "download" env PYTHONPATH=. .venv/bin/python -c "from indextts.utils.model_download import ensure_models_available as e; e('checkpoints_2')") || true
fi
sys_ok || { echo "audio-separator / Whisper install FAILED (logs: $LOGS)"; exit 1; }
tts_ok && [ -f $TTS/checkpoints_2/config.yaml ] || { echo "IndexTTS2 setup FAILED (logs: $LOGS)"; exit 1; }
w_ok || { echo "Some weights are missing (logs: $LOGS); the worker downloads what it needs itself."; }
[ $FAIL = 0 ] || echo "(a download failed: see above; the worker retries what it needs)"
$TTS/.venv/bin/python -c "import torch; print('index-tts torch', torch.__version__, '| GPU:', torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'NONE (CPU!)')"
python3 -c "import torch, onnxruntime as o; print('audio-separator torch', torch.__version__, '| GPU:', torch.cuda.is_available(), '| onnxruntime:', o.get_available_providers())"

# ---------------------------------------------------------------- report: time per part
python3 - "$((SECONDS - T0))" <<'EOF'
import json, sys
wall = int(sys.argv[1])
parts = []
for l in open('/content/setup_parts.txt'):
    n, s, how = l.rstrip('\n').split(' ', 2)
    parts.append({"part": n, "seconds": int(s), "source": how})
print(f"\n{'part':26} {'time':>6}  source")
for p in parts:
    print(f"{p['part']:26} {p['seconds']:>5}s  {p['source']}")
busy = sum(p["seconds"] for p in parts)
print(f"{'SETUP total (wall clock)':26} {wall:>5}s  (parts add up to {busy}s; the rest ran in parallel)")
dl = {p["part"]: p["seconds"] for p in parts if p["source"] == "download"}
json.dump(dl, open('/content/downloads.json', 'w'))
json.dump({"seconds": wall, "parts": parts}, open('/content/setup.json', 'w'))
EOF

# ---------------------------------------------------------------- optional: save to the Drive cache (background)
if [ "$MODE" != off ]; then
  : > /content/runtime_cache_save.sh
  w_ok && echo "$RC save weights $K_W $W_PATHS" >> /content/runtime_cache_save.sh
  if [ "$MODE" = full ]; then
    [ $TTS_SAVE = 1 ] && [ -n "$REV" ] && echo "$RC save env $K_ENV --exclude=$TTS/checkpoints_2 $TTS /root/.local/share/uv/python" >> /content/runtime_cache_save.sh
    [ $SYS_SAVE = 1 ] && echo "$RC pip-save sysdeps $K_SYS" >> /content/runtime_cache_save.sh
  fi
  if [ -s /content/runtime_cache_save.sh ]; then
    # each save prints its size first and is skipped if it would leave < 3 GB free on Drive
    setsid nohup bash /content/runtime_cache_save.sh > /content/runtime_cache.log 2>&1 < /dev/null &
    echo "Saving to the Drive runtime cache ($MODE) in the background: log /content/runtime_cache.log"
  fi
fi

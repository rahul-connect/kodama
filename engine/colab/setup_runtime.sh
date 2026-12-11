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
# M7c environment cache (Settings "Speed up GPU setup", off by default): ENV_CACHE_IN / ENV_CACHE_OUT (env_cache.py).
#  One zstd archive of the ready environment replaces the venv build and the system packages; weights still download.
# Prints the time of every part. Idempotent: re-running in the same session is fast.
set -uo pipefail
export UV_LINK_MODE=copy
unset GEMINI_API_KEY GROQ_API_KEY   # only the worker needs them
JOB=/content/job
RC="python3 $JOB/runtime_cache.py"
MODE=${RUNTIME_CACHE_MODE:-off}; [ -z "${RUNTIME_CACHE:-}" ] && MODE=off
FORMAT=3                       # bump when what goes into a cache part changes (3: the M8a rename, /root/.cache/kodama + .kodama_ok)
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

# ---------------------------------------------------------------- M7c: stored environment (env_cache.py)
EC=0; [ -n "${ENV_CACHE_IN:-}${ENV_CACHE_OUT:-}" ] && [ -f $JOB/env_cache.py ] && EC=1
EC_RESTORE_PID=""; EC_OK=0
NOSEP=${SETUP_SKIP_SEPARATOR:-0}   # 1: a re-dub with the separation cached (remote_job.sh): no audio-separator
if [ $EC = 1 ]; then
  NOSEP=0   # the stored environment always has everything
  CUDAV=$(python3 -c "import torch; print(torch.version.cuda)" 2>/dev/null)
  EC_REV=$(git ls-remote https://github.com/index-tts/index-tts.git HEAD 2>/dev/null | cut -c1-12)
  # what setup installs besides IndexTTS2's own lock (pinned by the commit): the system packages and how the venv is made
  EC_REQS=$(echo -n "audio-separator[gpu] openai-whisper onnxruntime-gpu hf_xet colab_torch=${SETUP_COLAB_TORCH:-0}" | sha1sum | cut -c1-12)
  K_EC=$(python3 $JOB/env_cache.py key "$PYV" "$TORCHV" "${CUDAV:-none}" "${EC_REV:-unknown}" "$EC_REQS")
  echo "environment cache: key $K_EC (python $PYV, torch $TORCHV, CUDA ${CUDAV:-none}, IndexTTS2 ${EC_REV:-unknown})"
  python3 $JOB/env_cache.py sys-before
  if [ -n "$EC_REV" ] && [ -n "${ENV_CACHE_IN:-}" ] && [ ! -f $TTS/.venv/.kodama_ok ]; then
    part env_restore "stored environment (zstd)" python3 $JOB/env_cache.py restore "$K_EC" & EC_RESTORE_PID=$!
  fi
fi

# ---------------------------------------------------------------- weights (optional Drive cache)
w_ok() { [ -f $CKPT/config.yaml ] && [ -f /content/sep-models/model_bs_roformer_ep_317_sdr_12.9755.ckpt ] \
         && ls /root/.cache/whisper/*turbo*.pt >/dev/null 2>&1 && [ -f /root/.cache/kodama/models/voxceleb_resnet34_LM.onnx ]; }
W_PATHS="$CKPT /content/sep-models /root/.cache/whisper /root/.cache/kodama/models"
if [ "$MODE" != off ]; then
  HFREV=$(python3 -c "from huggingface_hub import HfApi; print(HfApi().model_info('IndexTeam/IndexTTS-2').sha[:12])" 2>/dev/null || echo unknown)
  K_W=$(key "weights $FORMAT $HFREV bs_roformer_ep_317 whisper-turbo wespeaker-voxceleb-resnet34-LM")
  w_ok || part weights_restore "Drive cache" $RC restore weights "$K_W" $CKPT || true
fi

# ---------------------------------------------------------------- start downloads that need nothing else
# IndexTTS2's code first (seconds): its helper-weight download runs with Colab's python, next to the venv build
[ -n "$EC_RESTORE_PID" ] || [ -f $TTS/pyproject.toml ] || { rm -rf $TTS && git clone -q --depth 1 https://github.com/index-tts/index-tts.git $TTS; }
python3 -c "import hf_xet" 2>/dev/null || uv pip install -q --system --break-system-packages hf_xet >/dev/null 2>&1 || true
helpers_sys() {  # w2v-bert, codec, CAMPPlus, BigVGAN into checkpoints_2/hf_cache (the venv repeats it if this fails)
  # the real folder, not the checkpoints_2 link: through the link IndexTTS2 copies a file onto itself (SameFileError)
  cd $TTS && PYTHONPATH=. python3 -c "from indextts.utils.model_download import ensure_models_available as e; e('$CKPT')" \
    && touch $CKPT/.helpers_ok
}
PIDS=()
if [ ! -f $CKPT/config.yaml ]; then
  { part indextts2_weights "download (hf_xet, 16 at a time)" python3 -c "from huggingface_hub import snapshot_download as s; s('IndexTeam/IndexTTS-2', local_dir='$CKPT', max_workers=16)" \
      && { [ -n "$EC_RESTORE_PID" ] || part indextts2_helper_weights "download (next to the venv)" helpers_sys; }; } &
  PIDS+=($!)
fi
[ -f /root/.cache/kodama/models/voxceleb_resnet34_LM.onnx ] && skip speaker_model "already here" || {
  part speaker_model "download" python3 -c "import sys; sys.path.insert(0, '$JOB'); import speaker_embed as s; s.model_path()" & PIDS+=($!); }

# ---------------------------------------------------------------- system packages (in parallel with the venv)
# audio-separator[gpu] + Whisper into Colab's python, keeping Colab's torch (constraint file)
if [ -n "$EC_RESTORE_PID" ]; then  # the stored environment first (it has the system packages too)
  wait "$EC_RESTORE_PID" && EC_OK=1
  [ $EC_OK = 1 ] || { rm -rf $TTS/.venv; }
  [ -f $TTS/pyproject.toml ] || { rm -rf $TTS && git clone -q --depth 1 https://github.com/index-tts/index-tts.git $TTS; }
fi
SYS_PKGS='"audio-separator[gpu]" openai-whisper'; SYS_IMPORT="audio_separator, whisper"
[ "$NOSEP" = 1 ] && { SYS_PKGS="onnxruntime-gpu openai-whisper"; SYS_IMPORT="whisper"; }
sys_ok() { python3 -c "import $SYS_IMPORT, onnxruntime as o, sys; sys.exit('CUDAExecutionProvider' not in o.get_available_providers())" 2>/dev/null; }
sysdeps() {
  python3 -c "import importlib.metadata as m
for p in ('torch', 'torchaudio', 'torchvision'):
    try: print(f'{p}=={m.version(p)}')
    except m.PackageNotFoundError: pass" > /content/torch_pin.txt
  pip uninstall -y -q onnxruntime 2>/dev/null || true   # the CPU build would shadow onnxruntime-gpu
  eval uv pip install -q --system --break-system-packages --override /content/no_torch.txt $SYS_PKGS && sys_ok && return 0
  echo "uv could not install them; pip instead"
  eval pip install -q -c /content/torch_pin.txt $SYS_PKGS && sys_ok
}
# "never" markers: uv leaves Colab's torch (a +cu local version it would not match) out of every resolution
printf 'torch ; sys_platform == "never"\ntorchaudio ; sys_platform == "never"\ntorchvision ; sys_platform == "never"\n' > /content/no_torch.txt
after_sysdeps() {  # weights that need audio-separator / whisper
  if [ "$NOSEP" = 1 ]; then skip separation_model "not needed (cached)"
  elif [ -f /content/sep-models/model_bs_roformer_ep_317_sdr_12.9755.ckpt ]; then skip separation_model "already here"
  else
    part separation_model "download" audio-separator --download_model_only --model_filename model_bs_roformer_ep_317_sdr_12.9755.ckpt --model_file_dir /content/sep-models
  fi
  ls /root/.cache/whisper/*turbo*.pt >/dev/null 2>&1 && skip whisper_turbo "already here" || \
    part whisper_turbo "download" python3 -c "import whisper, os; whisper._download(whisper._MODELS['turbo'], os.path.expanduser('~/.cache/whisper'), False)"
}
K_SYS=$(key "sysdeps $FORMAT $PYV $TORCHV audio-separator[gpu] openai-whisper")
SYS_SAVE=0
if sys_ok; then
  skip sysdeps "$([ $EC_OK = 1 ] && echo 'stored environment' || echo 'already here')"; after_sysdeps & PIDS+=($!)
elif [ "$MODE" = full ] && part sysdeps_restore "Drive cache" $RC pip-restore sysdeps "$K_SYS" && sys_ok; then
  after_sysdeps & PIDS+=($!)
else
  $RC pip-before
  SYS_SAVE=1
  { part sysdeps "uv (Colab torch kept)" sysdeps && after_sysdeps; } & PIDS+=($!)
fi

# ---------------------------------------------------------------- IndexTTS2 venv
tts_ok() { [ -f $TTS/.venv/.kodama_ok ] && PYTHONPATH=$TTS $TTS/.venv/bin/python -c "import torch, indextts; assert torch.cuda.is_available()" 2>/dev/null; }
REUSE=0
[[ "$PYV" =~ ^3\.1[01]$ && "$TORCHV" == 2.8.* ]] && REUSE=1
# 1: try IndexTTS2 on Colab's own torch first. Off: measured 2026-12-04 it saves only ~20 s (the venv still installs
# ~140 s of other packages) and the venv's protobuf breaks Colab's (ImportError runtime_version), so it falls back anyway.
COLAB_TORCH=${SETUP_COLAB_TORCH:-0}
REV=""
if [ "$MODE" = full ]; then
  REV=$(git ls-remote https://github.com/index-tts/index-tts.git HEAD 2>/dev/null | cut -c1-12)
  K_ENV=$(key "env $FORMAT ${REV:-unknown} $PYV $TORCHV $REUSE")
fi
venv_reuse() {  # Colab's torch/CUDA via system site-packages; everything else from IndexTTS2's lock
  local skip_pk; skip_pk=$(grep -oE '^name = "(torch|torchaudio|torchvision|triton|nvidia-[a-z0-9-]+)"' uv.lock | cut -d'"' -f2 | sort -u | sed 's/^/--no-install-package /')
  uv venv -q --python "$SYSPY" --system-site-packages .venv && UV_PYTHON="$SYSPY" uv sync $skip_pk
}
venv_colab_torch() {  # Colab's torch via system site-packages; IndexTTS2's pinned deps (transformers 4.52 …) in the venv
  python3 - > /content/tts_deps.txt <<'PY' || return 1
import tomllib
for d in tomllib.load(open('pyproject.toml', 'rb'))['project']['dependencies']:
    print(d)
PY
  uv venv -q --python "$SYSPY" --system-site-packages .venv \
    && uv pip install -q --python .venv/bin/python -r /content/tts_deps.txt --override /content/no_torch.txt
}
tts_import_ok() {  # the real import (transformers API) on the GPU, not only the package
  PYTHONPATH=$TTS .venv/bin/python -c "import torch; assert torch.cuda.is_available(); import indextts.infer_v2" > $LOGS/tts_import.log 2>&1
}
install_tts() {
  [ -f $TTS/pyproject.toml ] || { rm -rf $TTS && git clone -q --depth 1 https://github.com/index-tts/index-tts.git $TTS; }
  cd $TTS || return 1
  rm -rf .venv
  if [ $REUSE = 0 ] && [ "$COLAB_TORCH" = 1 ] && part indextts_env "uv pip, Colab torch $TORCHV (python $PYV)" venv_colab_torch \
       && tts_import_ok && touch .venv/.kodama_ok; then
    return 0
  fi
  [ $REUSE = 0 ] && [ "$COLAB_TORCH" = 1 ] && { echo "IndexTTS2 on Colab's torch did not work ($(tail -1 $LOGS/tts_import.log 2>/dev/null)); its own torch instead."; rm -rf .venv; }
  if [ $REUSE = 1 ] && part indextts_env "uv sync, Colab torch $TORCHV reused" venv_reuse && touch .venv/.kodama_ok && tts_ok; then
    return 0
  fi
  [ $REUSE = 1 ] && echo "Reusing Colab's torch did not work; installing IndexTTS2's own torch."
  rm -rf .venv
  part indextts_env "uv sync (own torch 2.8: Colab has python $PYV / torch $TORCHV)" uv sync && touch .venv/.kodama_ok
}
TTS_SAVE=0
if tts_ok; then
  skip indextts_env "$([ $EC_OK = 1 ] && echo 'stored environment' || echo 'already here')"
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
if [ -f $CKPT/.helpers_ok ]; then skip indextts2_helper_weights "already here"
else (cd $TTS && part indextts2_helper_weights "download" env PYTHONPATH=. .venv/bin/python -c "from indextts.utils.model_download import ensure_models_available as e; e('$CKPT')" && touch $CKPT/.helpers_ok) || true
fi
sys_ok || { echo "audio-separator / Whisper install FAILED (logs: $LOGS)"; exit 1; }
tts_ok && [ -f $TTS/checkpoints_2/config.yaml ] || { echo "IndexTTS2 setup FAILED (logs: $LOGS)"; exit 1; }
w_ok || { echo "Some weights are missing (logs: $LOGS); the worker downloads what it needs itself."; }
[ $FAIL = 0 ] || echo "(a download failed: see above; the worker retries what it needs)"
$TTS/.venv/bin/python -c "import torch; print('index-tts torch', torch.__version__, '| GPU:', torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'NONE (CPU!)')"
python3 -c "import torch, onnxruntime as o; print('audio-separator torch', torch.__version__, '| GPU:', torch.cuda.is_available(), '| onnxruntime:', o.get_available_providers())"

# ---------------------------------------------------------------- warm the model load (warm-up sessions only)
# Only when nothing else runs (SETUP_PREWARM=1, set by a warm-up): measured 2026-12-04, doing it next to a job made the
# first IndexTTS2 load slower on the 2-CPU VM (185 s against 133 s), because it competes for disk and CPU.
[ "${SETUP_PREWARM:-0}" = 1 ] && setsid nohup bash -c "find $CKPT /root/.cache/whisper /content/sep-models -type f -size +1M -exec cat {} + > /dev/null 2>&1;
  $TTS/.venv/bin/python -m compileall -q -j 2 $TTS/indextts $TTS/.venv/lib > /dev/null 2>&1" > /dev/null 2>&1 < /dev/null &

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

# ---------------------------------------------------------------- M7c: store the environment (background, after a normal install)
EC_DONE=$(python3 -c "import json; print(json.load(open('/content/env_cache_state.json')).get('state', ''))" 2>/dev/null)
case "$EC_DONE" in saving|saved|restored|skipped) EC_OK=1 ;; esac   # this VM already did it (a reused session)
if [ $EC = 1 ] && [ $EC_OK = 0 ] && [ -n "${ENV_CACHE_OUT:-}" ] && [ -n "$EC_REV" ] && tts_ok && sys_ok; then
  UVPY=""; readlink -f $TTS/.venv/bin/python | grep -q "^/root/.local/share/uv/python" && UVPY=/root/.local/share/uv/python
  python3 -c "import json; json.dump({'state': 'saving'}, open('/content/env_cache_state.json', 'w'))"
  # nice: the dub starts at once and keeps the CPU; the engine waits for the save before it stops the VM
  setsid nohup nice -n 10 python3 $JOB/env_cache.py save "$K_EC" $TTS $UVPY > /content/env_cache.log 2>&1 < /dev/null &
  echo "Storing the environment for the next runs in the background: log /content/env_cache.log"
elif [ $EC = 1 ] && [ $EC_OK = 0 ]; then
  python3 -c "import json; json.dump({'state': 'skipped', 'reason': 'setup incomplete or no IndexTTS2 commit'}, open('/content/env_cache_state.json', 'w'))"
fi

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

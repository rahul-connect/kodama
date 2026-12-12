# Kodama — the original proof of concept (SPEC)

## Goal
Take a Japanese anime episode and produce a short test clip (3–5 min) with an **English dub track** where each line:
- sounds like the **original Japanese voice actor** (zero-shot voice cloning),
- carries the **same emotion** as the original line (shouting, crying, whispering…),
- **fits the same time slot** as the original line,
- sits on top of the **original music and sound effects**.

This is only a proof of concept. Success = the user plays the output MKV in VLC/IINA, switch to the English track, and it feels like a real dub.

## Hardware & constraints (important)
- Target machine: **an 8 GB Apple silicon Mac**. Do NOT install PyTorch or any heavy ML model on the Mac. The Mac side must stay lightweight (ffmpeg, subtitle parsing, one LLM API call, zipping).
- All GPU work runs on **free Google Colab (T4 GPU, 16 GB VRAM)** via a notebook. No paid services, no credit cards, no Modal.
- LLM for translation/adaptation: **Google Gemini free tier** via the official `google-genai` SDK (not the legacy `google-generativeai`). API key comes from `.env` (`GEMINI_API_KEY`). Model name configurable via `GEMINI_MODEL`; default to the current free-tier Gemini Flash model (check which one is current).
- Use modern Python: Python 3.11+, `uv` for env/deps, `pathlib`, type hints, `subprocess` for ffmpeg/ffprobe. No legacy patterns.
- Never commit `.env`. Add a `.gitignore` (`.env`, `input/`, `output/`, `work/`, `.venv/`).

## Architecture: 3 steps
```
[Mac] prepare.py  ->  output/job.zip
[Colab] notebook  ->  upload job.zip, Run all, download results.zip
[Mac] assemble.py ->  output/<name>_dubbed.mkv
```

### Folder layout
```
anime-dub-poc/
  SPEC.md
  README.md                 # create: exact run instructions for the user
  .env                      # GEMINI_API_KEY=... (the user creates this)
  pyproject.toml
  input/                    # the episode goes here (+ .srt/.ass if subs are external)
  src/kodama_engine/
    prepare.py
    subtitles.py
    adapt.py                # Gemini dub-script adaptation
    assemble.py
  colab/
    colab_worker.py         # all GPU logic lives here (testable, versioned)
    dub_generate.ipynb      # thin notebook: GPU check, upload, install, run worker, download
  output/
```

## Step 1 — prepare.py (Mac)
CLI: `uv run prepare --start 00:05:00 --duration 240 [--video input/x.mkv] [--sub-track N]`

1. Check `ffmpeg`/`ffprobe` exist; if not, tell the user to `brew install ffmpeg`.
2. Find the video in `input/` (if only one, use it).
3. **Find English subtitles**, in this order:
   - external file next to the video with the same stem (`.srt`, `.ass`, `.ssa`, `.vtt`), or any single subtitle file in `input/`;
   - otherwise embedded subtitle streams via `ffprobe`. Prefer English, prefer a "Full"/"Dialogue" track; skip tracks titled Signs/Songs/Forced. If ambiguous, print the list and require `--sub-track`.
   - Extract embedded subs with ffmpeg, keep `.ass` format when possible.
4. **Parse & clean** with `pysubs2`:
   - keep only events overlapping the clip window, shift times to clip-relative;
   - drop non-dialogue: styles/names containing sign, song, op, ed, kara, title, note, typeset; lines with `\pos`/`\move` typesetting; karaoke tags; empty text;
   - strip ASS override tags and `\N` → space;
   - merge exact duplicate overlapping events.
   - Print a summary table (id, start, end, duration, text).
5. **Cut the clip**: 
   - `clip_audio.wav` (original mixed audio, 44.1 kHz stereo) for the window;
   - `clip_video.mp4` for the window, re-encoded accurately (use `h264_videotoolbox` on Mac for speed, fallback `libx264 -preset veryfast`), keep original Japanese audio inside it.
6. **Adapt dub script with Gemini** (`adapt.py`), one batched call (chunk if long), structured JSON output via response schema:
   - input per line: id, duration_s, subtitle text, plus previous/next lines for context;
   - output per line: `dub_text` (natural spoken English, same meaning, sized to be speakable in duration_s at roughly 2.5–3 words/second), `skip` (true for non-verbal/untranslatable lines like grunts, screams, "Ehh?!", which we keep as original audio), `emotion_hint` (short text, e.g. "angry shouting").
   - keep character names; drop Japanese honorifics unless meaningful.
   - cache the result in `work/` so re-runs don't spend API quota.
7. Write `work/job/`: `clip_audio.wav`, `lines.json` (id, start, end, duration, sub_text, dub_text, skip, emotion_hint), a copy of `colab/colab_worker.py`. Zip to `output/job.zip`. Print next-step instructions.

## Step 2 — Colab (GPU)
`dub_generate.ipynb` cells:
1. Check GPU (`nvidia-smi`); stop with a clear message if no GPU (tell the user: Runtime → Change runtime type → T4 GPU).
2. Upload `job.zip` (`google.colab.files.upload`), unzip.
3. Install deps (idempotent): IndexTTS2 from `https://github.com/index-tts/index-tts` + weights `IndexTeam/IndexTTS-2` from Hugging Face, `audio-separator` (for vocal separation). Watch for conflicts with Colab's preinstalled torch; pin what's needed. Use fp16 on T4 (no bf16).
4. `!python colab_worker.py --job /content/job`
5. Zip and download `results.zip`.

`colab_worker.py`:
1. **Separate** `clip_audio.wav` → `vocals.wav` + `background.wav` (music+SFX) using `audio-separator` with a BS-RoFormer vocal model (fallback: htdemucs).
2. For each line with `skip=false`:
   - cut a **reference clip** from `vocals.wav` at [start-0.1s, end+0.1s];
   - **voice + emotion trick**: call IndexTTS2 with that same clip as `spk_audio_prompt` (timbre) AND as `emo_audio_prompt` (emotion). Text = `dub_text`.
   - **duration**: check the index-tts repo for the duration/token-count control in the public inference API and use it to target the line's duration. If not exposed, generate naturally, then time-stretch with ffmpeg `atempo` within 0.85–1.20×; if still too long, let it run into the following silence gap but never overlap the next dubbed line (trim with a short fade as last resort).
   - log per line: ref length, generated length, stretch ratio, warnings (ref < 1.5 s = timbre may be weak).
3. **Build the English track**: silent track of clip length; place each generated line at its start time; roughly match each line's loudness to the original vocal segment; for `skip=true` lines, paste the **original vocals** segment back (keep the real grunts/screams). Mix with `background.wav`, light limiter to avoid clipping → `english_mix.wav` (44.1 kHz stereo).
4. Output `results/`: `english_mix.wav`, `lines/<id>.wav`, `report.json`. Zip to `results.zip`.
5. Must be resumable: skip lines already generated if re-run after a Colab disconnect.

## Step 3 — assemble.py (Mac)
CLI: `uv run assemble [--results output/results.zip]`
- Unzip results; mux with ffmpeg into `output/<name>_dubbed.mkv`:
  - video from `clip_video.mp4` (copy, no re-encode),
  - audio track 1: English dub (default, language `eng`, title "English (AI dub)"),
  - audio track 2: original Japanese (language `jpn`),
  - English subtitle track (clip-relative).
- Print a short quality report from `report.json`: lines over-stretched, lines with short references, skipped lines.

## Non-goals for this PoC
Speaker diarization, per-character voice bank, desktop UI, lip sync, batch episodes, real-time playback. (Planned later: Flutter desktop app with media_kit + Python engine.)

## Definition of done
1. `uv run prepare --start ... --duration 240` produces `output/job.zip`.
2. Notebook runs top-to-bottom on a free T4 with only "upload" and "download" as manual steps.
3. `uv run assemble` produces an MKV that plays in VLC/IINA with switchable English/Japanese tracks.
4. README explains every step for someone who has never used Colab.

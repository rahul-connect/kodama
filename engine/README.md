# Kodama — engine

The Python engine of the monorepo (see `../CLAUDE.md`). Run every command from the
repository root; data folders (`input/`, `work/`, `output/`, `glossary/`, `settings/`, `.env`)
live there too.

Takes a Japanese anime episode and makes a short clip with an **English dub track**.
Each line is voice-cloned from the original actor (IndexTTS2), carries the original
emotion, is fitted to the original timing, and sits on the original music/SFX.

```
[Mac]   uv run prepare   ->  output/job.zip
[Colab] dub_generate.ipynb: upload job.zip, Run all, results.zip downloads
[Mac]   uv run assemble  ->  output/<name>_dubbed.mkv
```

The Mac side is lightweight (ffmpeg, subtitle parsing, one Gemini API call). All GPU
work runs on a free Colab T4.

---

## 0. One-time setup (Mac)

```bash
brew install ffmpeg uv
```

Create `.env` in the project folder:

```
GEMINI_API_KEY=your-key-from-aistudio.google.com
# optional, default is gemini-3.8-flash:
# GEMINI_MODEL=gemini-3.8-flash
# optional, free at console.groq.com: used when Gemini is overloaded
# GROQ_API_KEY=...
```

**LLM fallback order** (dub script, word-range fixes, speaker attribution, name list, speaker
judge, and the Colab rewrite loop): Gemini best → Gemini second → **Groq**
(`openai/gpt-oss-120b`) → Gemini flash-lite. Without a Groq key, Gemini 3.5 flash takes
Groq's place. Groq's free plan allows ~30 requests and ~8,000 tokens a minute, so Groq
gets smaller requests and the client waits when the budget is used up. prepare prints which
provider answered each step (also stored in the job as `llm_log`). Only flash-lite answers
are "weak" (provisional): `--redo-weak` asks again.

Check the key works:

```bash
uv run gemini-check
```

If the main Flash model is overloaded (HTTP 503), the script falls back to
`gemini-3.7-flash`, then `gemini-3.5-flash`, then `gemini-3.5-flash-lite`.
It prints which model answered.

## 1. Prepare the job (Mac)

Put the episode in `input/`, then run:

```bash
uv run prepare --start 00:04:03 --duration 80
```

This does the following:

- **Finds English subtitles.** It looks for an external `.srt`/`.ass` file first, then
  an embedded English track. If it can't decide, it lists the tracks; re-run with
  `--sub-track N`, where N is the stream index shown.
- **Cleans the lines.** It drops signs (ALL-CAPS lines, typesetting tags, sign/song
  styles), strips formatting, and shifts the times so they start at the clip.
  It prints the table of lines it kept.
- **Cuts the clip.** It writes `clip_audio.wav` (44.1 kHz stereo) and
  `work/clip_video.mp4`, encoded with VideoToolbox.
- **Splits dual-speaker subtitles.** A subtitle like "-Whoa! -Oh, it's you" becomes
  two lines. Prepare splits the time range in proportion to text length. On Colab,
  the worker moves the split point to the pause it finds in the separated vocals,
  which gives each speaker their own voice reference.
- **Writes the dub script.** It asks Gemini to adapt each line into English that can
  be spoken in the line's duration, with an emotion hint. Non-verbal lines like
  "U-Um…" are marked `skip`, so they keep the original Japanese audio. The result is
  cached in `work/cache/`, so re-runs don't spend quota. Delete that folder to force a
  new script.
  - Each line gets a word budget of about 3 words per second.
  - When the subtitle already exceeds that budget, the dub line must be shorter than
    the subtitle. A shorter rewrite is preferred over speeding the voice up.
  - Lines still over budget get one extra "shorten these" call.
  - Stammers ("I-I", "G-Good") are kept, and the emotion hint reflects them.
- **Applies manual fixes from `work/clips/<clip>/overrides.json`.** These are merged after Gemini
  runs, so they always win. Each rule matches the exact subtitle text, because line
  numbers shift when lines are split or the window changes:
  ```json
  {"lines": [
    {"match": "I-I see.", "dub_text": "I-I see.", "emotion_hint": "flustered"},
    {"match": "Huh? Who?", "skip": true},
    {"match": "Sawamura from Nagoya.", "occurrence": 2, "dub_text": "Sawamura from Nagoya?"}
  ]}
  ```
  `occurrence` is optional and counts from 1. It picks the Nth line with that text
  in the window, for lines that repeat. Without it, every matching line changes.
  Lines with an override are marked `(override)` in the printed table. Prepare
  also warns about rules that matched nothing in the window.
- **Writes `output/<clip>_job.zip`** (about 10 MB for 80 s). The clip ID is
  `<video>_<start>`, for example `Hajime_no_Ippo_sample_1330`. Every clip gets its own
  folder, `work/clips/<clip>/`, and its own output files
  (`<clip>_job.zip`, `<clip>_results.zip`, `<clip>_dubbed.mkv`), so clips never
  overwrite each other. If Google Drive for desktop is
  installed, it also copies the zip to `My Drive/anime-dub/job.zip`. You can set
  `DRIVE_DIR=/path/to/folder` in `.env` to override that folder.

## Jobs (optional): `uv run job`

The same steps, tracked in a local job store that survives restarts
(`~/Library/Application Support/Kodama/jobs.db`):

```bash
uv run job create input/Episode.mkv --output-dir ~/Movies/Dubbed   # --start 13:30 --duration 80 for a clip
uv run job estimate <id>          # GPU minutes and LLM requests vs what is left this week/today
uv run job start <id>             # prepare, then exports the job zip (manual GPU = the Colab notebook)
uv run job import-results <id> output/<clip>_results.zip            # assemble + evaluate
uv run job list | status <id> | pause <id> | resume <id> | cancel <id> | usage
```

Free-plan limits used by the estimate are in `limits.json` next to `jobs.db`. Edit them to match
your accounts. GPU hours are counted from each results zip's GPU sessions; LLM requests are
counted as they are made.

### Without the notebook: `--gpu colab` or `--gpu kaggle`

```bash
uv run job start <id> --gpu colab    # your Colab account; or --gpu kaggle (your Kaggle account)
```

The job is prepared, run on a remote GPU, downloaded, assembled and evaluated without a browser.
Starting it again after the Mac slept or lost its connection re-attaches to the same run.

- **Colab**, one-time setup: `uv tool install google-colab-cli`, then run `colab sessions` and
  log in (open the URL, **tick every box**, paste the code). The login stays in the macOS
  keychain. Each job gets its own GPU runtime (`kodama-<job id>`), which is released at the end.
  Keys from `.env` are uploaded as their own file and deleted on the GPU at once. Colab gives
  only one GPU runtime at a time: close notebook runtimes first. A copy of the progress cache
  is downloaded after each finished chunk, so a lost runtime resumes instead of starting over.
- **Kaggle**, one-time setup: `uv tool install 'kaggle>=1.8' --with six` and
  `KAGGLE_API_TOKEN=...` in `.env`. The job zip becomes a private dataset and the run a private
  GPU notebook (`kodama-<job id>`). Kaggle cannot pass secrets to a notebook through its API, so
  the GPU has no LLM key. Lines that still don't fit are rewritten by the Mac, and a short
  second run (from the cache) regenerates only those lines. Kaggle's GPU queue can take a while.
- Usage: `uv run job usage` (Colab in compute units per month, Kaggle in hours per week).
  For Colab the real balance (`colab usage`) is read before and after each run; units/hour
  estimates are only the fallback. The Colab CLI's log (`~/.config/colab-cli/colab.log`, which
  can hold Google tokens) is deleted after each run.
- `--gpu manual` (the notebook) always stays available.

### Local API for the app: `uv run engine serve`

Starts the engine's HTTP + WebSocket API on 127.0.0.1 (random port; the port and a per-start
token are printed and written to `engine.json` in the app-data folder). Everything `uv run job`
does is there, plus lines get/patch and re-dub. The contract, with curl/websocat examples, is
`docs/API.md`. Stop it with Ctrl-C or `POST /v1/shutdown`; remote GPU runs go on and are
re-attached on the next start.

## 2. Generate the dub on Google Colab (free GPU)

You need a Google account. Nothing else, and no payment.

1. Go to **https://colab.research.google.com**.
2. In the "Open notebook" dialog, choose the **Upload** tab, then pick
   `engine/colab/dub_generate.ipynb` from this project folder.
   - If the dialog doesn't show, use **File → Upload notebook**.
3. Turn on the GPU: **Runtime → Change runtime type → Hardware accelerator: T4 GPU → Save**.
   - The notebook asks for a T4 already, but check it.
   - If cell 1 says "No GPU!", you skipped this step.
4. **Runtime → Run all** (or Ctrl+F9 / ⌘F9).
   - If Colab warns "This notebook was not authored by Google", click **Run anyway**.
5. Getting `job.zip` into Colab. The **Settings** cell has `USE_DRIVE` on by default.
   - **Drive (no manual upload/download in Colab):**
     - Put `job.zip` in **My Drive/anime-dub/**: drag it in at drive.google.com, or
       let Google Drive for desktop sync it.
     - Cell 3 asks once to allow Drive access. Choose your account and click
       **Allow**.
     - The per-line cache is stored in `anime-dub/cache/` on Drive. A disconnect or a
       fresh Colab machine then reuses every finished line and the vocal separation.
   - **Without Drive** (or when `job.zip` isn't in that folder): cell 3 shows
     **Choose Files**. Pick `output/job.zip` and wait for 100%.
6. Wait while the rest runs. First run takes about 10–20 min:
   - **Cell 3** installs IndexTTS2 in its own Python 3.11 environment, using the
     repo's pinned torch 2.8. It downloads the `IndexTeam/IndexTTS-2` weights (about
     5 GB) and installs `audio-separator`.
   - **Cell 4** runs the worker:
     - It separates vocals from the music/SFX (BS-RoFormer, with htdemucs as fallback).
     - It generates each English line in the original voice and emotion.
     - It time-fits each line and mixes everything.
   - Each line logs its generated length vs. its slot, plus any warnings.
   - The first IndexTTS2 call also downloads a few small helper models.
   - Each stage logs the device it runs on, which should say `GPU Tesla T4`. A
     `WARNING` means it fell back to CPU.
   - Each stage also logs how long it took.
   - The final summary estimates the time for the whole episode.
7. Getting `results.zip` back:
   - **With Drive:** it is written to `My Drive/anime-dub/results.zip`.
   - **Without Drive:** it downloads automatically. Your browser may ask to allow
     downloads from colab.research.google.com; say yes.

**Caching and FRESH.**
- The vocal separation is cached under a hash of the clip's audio plus the separation
  model.
- Each generated line is cached under a hash of everything that shapes its sound:
  - the dub text;
  - its time slot;
  - the exact reference window cut from the vocals;
  - which separation that reference came from;
  - the voice settings (fp16, emotion strength, takes, stretch limits).
- The line number only names the cache file. An edited or renumbered line is always
  regenerated.
- To ignore all cached work and get a true timing measurement, tick **FRESH** in the
  Settings cell.

**If something goes wrong:**

- **Disconnected mid-run:** reconnect and **Run all** again, then re-upload
  `job.zip`. If the runtime survived, installs are skipped and finished lines are
  reused. If Colab gave you a fresh machine, everything reruns from scratch.
- **"You cannot currently connect to a GPU backend":** the free GPU quota ran out for
  today. Try again later.
- **Cell 3 or 4 shows red errors:** copy the last ~30 lines of the error and bring them
  back here.

## 3. Assemble the MKV (Mac)

`assemble` picks up the newest `<clip>_results.zip` from `output/`, the Drive folder
or `~/Downloads`.

If Google Drive for desktop is installed, skip this step: `assemble` picks up
`results.zip` from `My Drive/anime-dub/` by itself.

```bash
uv run assemble
```

Output: `output/<clip>_dubbed.mkv`, which contains:

- video (copied, not re-encoded);
- audio 1: **English (AI dub)**, the default track;
- audio 2: Japanese (original);
- English subtitles.

Open it in IINA or VLC and switch audio tracks to compare.

`assemble` also prints a quality report:

- lines sped up to 1.15× or more;
- lines with short voice references (under 1.5 s, so the timbre may be weak);
- skipped lines (original audio kept);
- lines that overlap the next one (nothing is cut);
- how each dual-speaker subtitle was split;
- which device each stage used, the stage timings, and the full-episode estimate.

## What the output MKV contains

- **Video:** copied from the source, never re-encoded. A clip therefore starts on the
  keyframe before it (up to a few seconds early) with the original audio until then.
- **Audio:** "English (AI dub)" (default), then every original track.
- **Subtitles:** "English (AI dub)" (default): the spoken text at the time it is spoken,
  and the original subtitle wherever nothing is dubbed (grunts, songs, on-screen signs,
  everything after the end of a partial dub). Then every original track, unchanged.
- Chapters and attachments (fonts) of the source. No other track is marked default.

## Mix

The English track is built in three layers:

1. **The dubbed English lines.**
2. **The original vocals, wherever no dubbed line is playing.** This keeps crowd
   chatter, breaths, grunts and skipped lines. The original voice fades out over
   40 ms just before each dubbed line and fades back in after it. It is also muted
   across the line's whole subtitle slot, so no Japanese tail sticks out when an
   English line is shorter.
3. **The separated music and SFX.**

A zero-latency soft limiter then prevents clipping.

## 4. Evaluate and compare versions (Mac)

```bash
uv run evaluate output/v1_dubbed.mkv output/Hajime_no_Ippo_sample_dubbed.mkv
```

This writes `output/eval/report.html`, `summary.txt` and `metrics.json`, and prints a
short summary. Versions are labelled v1, v2, … in argument order; use `name=path` to
pick your own labels. For each dubbed line, it compares the English against the
original Japanese:

| Metric | How | Flag |
|---|---|---|
| Timing | Silero VAD finds where the Japanese voice and the English voice start and end within the subtitle slot. Reports the start and end offsets in ms. | > 150 ms |
| Clarity | mlx-whisper (large-v3-turbo, runs locally) transcribes the English track; the result is compared with `dub_text` (word error rate) | WER > 25 % |
| Leftover Japanese | Whisper's language-ID score for Japanese in the line, plus how much of the original voice is still in the English track (needs separated vocals) | p(ja) > 0.3 / bleed > 0.2 |
| Voice consistency | How similar each English line sounds to the same speaker's other English lines, with the original Japanese as a baseline. Speakers come from the worker's voice-bank grouping, or the evaluator clusters them itself. | < 0.40 |
| Voice match | WeSpeaker speaker-embedding cosine similarity between the original line and the English line. Computed by the Colab worker on the GPU; for older runs, on the Mac CPU (ONNX). | < 0.3 |
| Volume | Level of the English voice vs the original voice | > 4 dB |
| AI judge | Gemini watches the original clip and the dubbed clip and scores emotion match and naturalness (1–5) per line, with a note. **Advisory only:** it sees about 1 frame per second, so it does not judge lip sync. | ≤ 2 |

The report has five sections:
- overall scores per version, with the best value in each row highlighted;
- the worst 5 lines of each version;
- a line-by-line table with the versions side by side, aligned by time (a split line
  in one version sits next to the combined line in another);
- a plain-text summary with a Copy button, to paste into a chat;
- the data sources used for each version.

**Where the data comes from:**
- `assemble` now embeds the line table (`report.json`) and the separated original
  vocals (`vocals.flac`) inside the MKV, so a renamed MKV still works.
- Older MKVs don't have this data. For those, put a `<name>.report.json` file next to
  the MKV.
- Without separated vocals, timing, voice and volume are measured on the mixed tracks,
  which is less precise. Once any run of the same clip includes `vocals.flac`, older
  versions of that clip automatically use the same vocals. You can also pass
  `--vocals file`.

Options:
- `--no-judge` skips the Gemini judge.
- `--no-whisper` skips transcription, WER and language ID.

Models used:
- Whisper (about 1.6 GB) downloads once, to `~/.cache/huggingface`.
- The VAD and speaker models (28 MB together) download to `~/.cache/kodama/models`.
- Nothing installs PyTorch. mlx-whisper's unused torch dependency is excluded in
  the root `pyproject.toml` (uv workspace overrides only work there).

## How timing is handled

Lines are timed to the **Japanese voice**, not the subtitle. Subtitles usually appear
about 150–250 ms before the actor starts speaking, so placing English at the subtitle
start makes it early.

1. **prepare** runs Silero VAD on the clip audio to estimate when the Japanese voice
   starts and stops in each line. The audio still has music in it, so this is
   approximate.
   - The time between start and stop is the line's **target**.
   - Gemini gets a word range for that target: 2.0–3.2 words per second, with both a
     minimum and a maximum.
   - Lines outside the range get one extra rewrite call, in either direction.
   - The printed table shows the target and word range for each line, and flags
     `<- too long` / `<- too short`. This includes your overrides.
2. **The worker** runs the same VAD again on the separated vocals, which is precise.
   - Each English line **starts at the Japanese voice start** and is fitted to the
     Japanese voiced length.
3. **Fitting a line.** IndexTTS2 has no duration control yet, so the worker:
   - generates the line, trims the silence, and takes a second take if stretching
     can't fix the first one;
   - then time-stretches it within **0.85–1.10×** so it ends within **±100 ms** of the
     Japanese end. It may run up to **150 ms** past the Japanese end when the next
     line doesn't start right after.
4. **Lines that still don't fit.** If a line is still more than 15 % too long or too
   short, `report.json` lists it under `needs_rewrite`, with the target length and a
   suggested word range. `assemble` prints that list. Fix those lines in
   `work/clips/<clip>/overrides.json`.
5. **Placement in the mix (nothing is ever cut).** Before a line goes into the mix, the
   leading and trailing silence or breath of the generated audio is trimmed, so the
   first word lands on the Japanese start. Then, in order:
   - the line runs on into following silence when there is some;
   - if it would reach the next line, the next line starts up to **150 ms** later;
   - if that is not enough, the line is sped up, staying within **1.10×** in total;
   - a line may also start up to 100 ms early when there is silence before it.
   Silence is only trimmed where it is quieter than **-45 dBFS**, and 100 ms of it is kept
   after the last word, so a word's decay is never lost. A fade is applied only to that
   silence. Whatever overlap is left (a few lines) is listed in `report.json` →
   `cut_lines` as "overlaps the next line".
   - **Lines the voice model stopped mid-word.** A line is listed as cut only if its
     audio ends loud (last 30 ms within 12 dB of its speech level) **and** Whisper does
     not hear its last word. A held vowel that ends loud but is complete is not listed.
6. **Re-mixing on the Mac (no GPU).** After changing the mix logic, download the Drive
   folder `My Drive/anime-dub/cache/<clip>/` (it holds every generated line and the
   separated stems) and run:

   ```bash
   uv run remix --cache ~/Downloads/<clip>
   ```

   The result goes to `output/remix/<clip>_results.zip` (the zip from Colab is left
   alone); assemble it with `uv run assemble --results output/remix/<clip>_results.zip`.
   Without the cache folder, the next Colab run re-mixes every chunk and regenerates
   only lines whose text, timing or voice changed.

## Character voices (voice bank)

- **Who speaks.** When the subtitle file names the speaker of a line (the ASS "Name"/actor
  field, e.g. `Takamura`, `ANN` → Announcer), that name is used as is and the LLM is not asked
  (a file that names every line needs no request at all); otherwise Gemini (or the fallback)
  guesses from the dialogue. `prepare` records where the names came from in `lines.json`
  (`speakers`) and prints a WARNING when they could not really be identified (a quarter or more
  of the lines unknown, nothing answered, or one guessed speaker given most of a scene); the
  app shows the same warning above the lines.
- **One voice per character.** Lines are grouped by character name.
  Each character has one 6-10 s reference, built from their cleanest, calmest, longest
  lines of the whole episode. Only lines with little music/noise left in the separated voice
  (the quiet instants between syllables stay quiet) are used, and only lines whose audio
  sounds like that character and not like another one; shouting is avoided; a short pure
  reference beats a longer mixed one. With less than 3 s of such speech the character gets
  no reference and a warning (`report.json` → `speakers[].warning`, shown in the app) and
  its lines use their own clip, rather than a reference of the wrong or a noisy voice.
- **Emotion still comes from each line's own clip.**
- **Wrong speakers are only listed, never moved.** `assemble` prints lines that clearly
  don't sound like their character, with who they sound like. Check them by ear with:

  ```bash
  uv run speakers
  ```

  For each line it shows the time, text, Gemini's guess and the audio's guess, then plays
  the original Japanese line and 3 s of each candidate's voice. Choose `1` (Gemini),
  `2` (audio), `3` (type a name), `r` (replay), `s` (skip) or `q` (save and quit). Choices
  are saved as `"character"` overrides; a second run shows only undecided lines
  (`--all` shows them all). Then run `uv run prepare --full`: only the lines whose
  character changed get a new voice. Each character keeps its voice reference as long
  as the lines it was built from still belong to that character.
- **Series voice library (M6).** After every dub the Mac adds each character's clean,
  audio-confirmed lines (same rules as above) to the series' library in the app-data folder
  (`voices/<series>/`: short mono clips + a speaker embedding each, at most 40 s per character,
  the best kept; computed from `results/vocals.flac`, no GPU). `prepare` ships the series'
  references in the job (`job/library/`); on the GPU a character with under 4 s of its own clean
  speech in the clip uses the library reference (`bank.source: "library"`), and a line nobody named
  that clearly sounds like a library character (similarity ≥ 0.6, 0.1 ahead of the next) gets that
  name. Newer workers also export the clean lines at full rate (`results/library/`). Without a
  library the worker's cache keys are as before. A library not used for 6 weeks is deleted unless
  kept (the app's Voices screen, `PATCH /v1/series/{id}`).
- **Any video (M6b).** `prepare` first looks at the video (`source.probe`, cached in
  `work/cache/source/`): the spoken language of each audio track (mlx-whisper on a 30 s sample;
  the tag is only a fallback), subtitles as text or image (PGS / VobSub cannot be read) and their
  language from the text. English subtitles → the normal path. Only other-language text
  subtitles → translated to English by the LLM chain (`llm.ask` step "translate subtitles"; timing,
  styles and ASS speaker names kept) into `work/clips/<clip>/english_ai.ass`. No usable subtitles →
  the speech is transcribed on the Mac (Silero VAD chunks ≤ 25 s, mlx-whisper in the detected
  language; `results/vocals.flac` when an earlier GPU run separated it), segments that clearly match
  a library voice get that name, then the same translation; the quality may be lower. In both cases
  the final MKV also gets that English as an "English (AI)" subtitle track. Only English speech →
  `ALREADY_ENGLISH` (not dubbed). `--subtitles-only` writes `output/<clip>_subtitled.mkv` (no dub,
  no GPU, every original track kept; English speech is only transcribed). `--audio-track N` picks
  the audio to dub; the default is the plan's (a non-English track; an English track is kept).
- **Unnamed minor speakers** ("Spectator 1", any name ending in a number) are grouped by voice.
- If only the weak Gemini model was available, all lines are grouped by voice instead.

## Names (automatic, per series)

- **Finding names.** prepare asks Gemini, once per subtitle file, for the Japanese
  names spoken in the episode. They go into `glossary/<series>.json`; the series is one show
  across its seasons: the file name is matched to a known series name or alias, or to the
  known series its name starts with ("Hajime no Ippo New Challenger 24", "… Rising 02" and
  "… S03E02" are all `glossary/hajime-no-ippo.json`). When adding a video the app asks the
  engine (`POST /v1/series/guess`, which also asks the LLM) and the user can confirm or change
  it (`prepare --series`); a confirmed name is remembered as an alias.
- **Checking them.** On Colab, Whisper transcribes each generated line that contains
  a name not yet checked for the series.
  - Heard correctly → `ok`. The name stays as written.
  - Misheard → the worker tries rule-based respellings in turn (Sawamura →
    Sawamoora → Sahwahmoora), with **no hyphens or spaces**. The first one Whisper
    hears as the name is kept (`respelled`), and the affected lines are regenerated
    with it. If none works → `unfixed`.
- **One spelling per name for the whole series.** Every line containing a name uses
  the glossary's spelling: the one Whisper heard correctly at the highest rate (name
  checks plus every generated line; the rate is smoothed, so a single lucky 1/1 doesn't
  beat 8/11). prepare prints the choice and the evidence per name.
- **Names under 70 %** (with at least 4 tries) are retried: before generating any line,
  the Colab worker tests up to 4 new respellings (no hyphens or spaces) on 3 of the
  name's lines and keeps whichever has the best rate. Only lines whose TTS text changes
  are generated again (prepare lists them in `work/clips/<clip>/regenerate.txt`; a
  respelling chosen on Colab regenerates the lines containing that name).
- **Reuse.** `assemble` saves these results to the glossary, and every later clip or
  episode of the series uses them. Respellings only change the text sent to the voice
  model, never the subtitles or `dub_text`.

## Colab setup, queue and Drive space

**Setup (cell 4)** runs once per session and prints the time of every part. Without any
Drive cache it is fast because:
- independent parts run in parallel: the IndexTTS2 weights and the speaker model download
  while the IndexTTS2 environment builds, and audio-separator + Whisper install at the same time;
- Colab's preinstalled torch/CUDA is kept for audio-separator and Whisper (pip may not replace
  it). The IndexTTS2 environment reuses it too when Colab's Python and torch match IndexTTS2's
  pins (Python 3.10/3.11, torch 2.8). Otherwise it installs its own torch 2.8; cell 4 says which;
- each file is downloaded once. Whisper is fetched only by setup, and the htdemucs fallback
  model only if the worker needs it.
- M6c (measured on fresh T4s, 2026-12-04): audio-separator + Whisper install with `uv pip`
  (Colab's torch excluded through an override file; pip is the fallback); the IndexTTS-2 weights
  download with hf_xet, 16 files at a time; IndexTTS2's helper weights download next to the
  environment build instead of after it; a re-dub whose separation is cached skips
  audio-separator and its model. The longest part is IndexTTS2's own environment (torch 2.8,
  160–280 s). IndexTTS2 on Colab's torch 2.14 is off (`SETUP_COLAB_TORCH=1` tries it): it saves
  only ~20 s and its protobuf breaks Colab's. A warm-up session (`SETUP_PREWARM=1`) also reads
  the weights into memory afterwards; next to a job that made the first load slower.

**RUNTIME_CACHE** (Settings cell) is `off` by default. `weights` keeps the model weights on
Drive (~6 GB); `full` also keeps the installed environments (~11 GB). Both use
**My Drive/anime-dub/runtime_cache/**. Each save prints its size first and is skipped when it
would leave less than 3 GB free on Drive. A missing or broken cache falls back to a normal
install.

**Queue.** One session works through every `*_job.zip` in My Drive/anime-dub/ (or all the
zips you upload) that has no newer `<clip>_results.zip`. Jobs run oldest first, and only the
newest zip of each clip is used.

**Drive cleanup.** Once a job's results zip is saved, its progress cache
(`My Drive/anime-dub/cache/<clip>/`) is deleted (CLEAN_CACHE_AFTER_JOB). This trades space for
time: the next job zip for the same clip regenerates every line, not only the changed ones.
Caches untouched for 14 days are also removed. The notebook prints how much it freed. Drive
keeps deleted files in its trash, where they still count against your storage until the trash
is emptied (or 30 days pass). To remove runtime_cache/ left by an older notebook, tick
DELETE_RUNTIME_CACHE, or delete the folder in drive.google.com and empty the trash.

## Colab secrets for automatic rewrites

In Colab, click the **key icon** in the left sidebar → **Add new secret** → name
`GEMINI_API_KEY`, paste your key as the value, and switch on **Notebook access**.
Optionally add `GROQ_API_KEY` the same way (used when Gemini is overloaded).
The key is never in the job zip, and the worker removes it from its environment
before starting any other program.

For each line that still does not fit, Gemini proposes one rewrite inside the word
range, preferring the subtitle wording. The line is regenerated once and the new text
is kept only if it fits better. `assemble` saves kept texts to
`work/clips/<clip>/rewrites.json`, which `prepare` reuses. Override texts are never
rewritten.

## Who speaks each line

`prepare` asks Gemini which character says each line (`character` in `lines.json`).
The worker never puts lines with different known characters in one voice group.
Conflicts are listed in `report.json` → `speaker_disagreements`. To correct one line
by hand, use `"speaker_like": <line number>` in the clip's overrides.

## Stammers

Only the text sent to the voice model changes: `Th-There` → `Th... there`. Whisper
checks every stammered line. If it is misheard, the worker tries `There, there`, then
`There`. Subtitles and `dub_text` keep the stammer.

## Full episode

```bash
uv run prepare --full
```

- **Opening / ending** are found from chapter names (Opening, OP, Intro, Ending, ED,
  Credits), song/karaoke styles and ♪ marks in any subtitle track. They keep the
  original audio. Dialogue after the ending song (next-episode preview) is dubbed.
  Check the printed ranges; `--keep-original MM:SS-MM:SS` (repeatable) replaces a range
  it overlaps or adds a new one, and `--keep-original none` clears the detected ones.
- **Gemini**: the number of requests is printed first, and every answer is cached at
  once. If only the weak fallback model (flash-lite) answered, its speaker names are
  used as labels and voices are grouped by sound alone. Re-run later with
  `--redo-weak` to replace such answers.
- **Overrides of earlier clips** are not used unless you add `--use-clip-overrides`.
- **Colab**: the whole episode's voices are separated first (in ~3-minute pieces), then
  it is dubbed in ~3-minute chunks. Everything is saved as it finishes. After a
  disconnect choose **Run all** again, with FRESH off. Cell 7 gives partial results.
- **Assemble** builds a watchable MKV from partial results too
  (`<clip>_dubbed_partial.mkv`, with a chapter where the dub ends). The video is copied,
  not re-encoded.
- **Any Colab GPU** works: bf16 on L4/A100, fp16 on T4.

```bash
uv run evaluate clip=output/Hajime_no_Ippo_sample_1330_dubbed.mkv full=output/Hajime_no_Ippo_sample_full_dubbed.mkv --window 13:30-14:50
```

Without `--window`, a full episode gets a per-2-minute breakdown. The AI judge only runs
on full episodes with `--judge --window ...`.

## Layout

```
engine/src/kodama_engine/prepare.py      # step 1 CLI (per-clip folder + <clip>_job.zip)
engine/src/kodama_engine/subtitles.py    # find / extract / clean / split subtitles
engine/src/kodama_engine/adapt.py        # Gemini dub script (word budget from Japanese speech) + overrides
engine/src/kodama_engine/glossary.py     # per-series name glossary (Gemini extraction, merge of Colab checks)
engine/src/kodama_engine/paths.py        # where code (ENGINE_ROOT, COLAB_DIR) and data (DATA_ROOT) live
engine/src/kodama_engine/clips.py        # clip ids, folders, file names
engine/src/kodama_engine/assemble.py     # step 3 CLI
engine/src/kodama_engine/evaluate.py     # step 4 CLI (+ evalaudio.py, evaljudge.py)
engine/colab/colab_worker.py      # all GPU logic (copied into each job zip)
engine/colab/vad.py               # Silero VAD, shared by prepare / worker / evaluator
engine/colab/speaker_embed.py     # WeSpeaker embeddings + speaker clustering, shared by worker / evaluator
engine/colab/asr.py               # Whisper for the name check (Colab)
engine/colab/names_check.py       # name matching + romaji respelling rules
engine/colab/dub_generate.ipynb   # thin Colab notebook
engine/tests/              # regression test (prepare -> fake worker -> assemble)
glossary/<series>.json     # name spellings per series (keep it)
work/clips/<clip>/         # job/, results/, overrides.json for that clip
```

## Speed

On the first 1330 run, separating 80 s took 135 s of inference plus 4 s of model load.
With **BENCHMARK** on, the worker compares fp32, autocast, native fp16, fp16 with less
window overlap, and htdemucs on the same clip, and uses the fastest one whose bleed is
similar. There are no true stems to compare with, so bleed is estimated: speech that
Silero still hears in the background, how much of the voice is in the background, and
how much music is in the vocals. `assemble` saves the choice to
`settings/separation.json`. Batch size has no effect: audio-separator ignores it for
RoFormer models.

IndexTTS2 options on a T4: fp16 is on. The GPT accel engine needs flash-attn 2, which
does not support the T4. The benchmark measures fewer beams and fewer diffusion steps,
reports them and saves clips to `tts_bench/`. The default is `--tts-quality fast` (1 beam, 15
steps); `high` is 3 beams, 25 steps. Both benchmarks are off unless **BENCHMARK** is ticked.

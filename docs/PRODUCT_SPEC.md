# PRODUCT_SPEC — Kodama (formerly AI Dub Studio)

A desktop app (macOS first, Windows next) that dubs a user's own video files into English with AI voices that keep each original character's **voice** and **emotion**, timed to the original speech. Everything runs on the user's machine or on GPU accounts the user owns. No hosted server, no database in the cloud.

This spec turns the working proof of concept (`anime-dub-poc`) into a polished product. The PoC engine is proven on a full 23-minute episode: one voice per character, no cut-off words, resume after disconnect, all original tracks preserved.

---

## 1. Principles (non-negotiable)

1. **Two clicks for the normal case:** drop video(s) → **Dub**. Sensible defaults, no jargon.
2. **Never lose work:** jobs resume after disconnects, sleep or crashes; partial dubs are always watchable.
3. **Plain errors with a fix:** every failure says what happened and what to do (or does it automatically).
4. **Quality is measured, not guessed:** the evaluator runs silently after every job; the user only sees the few lines worth a look, with one-click fixes.
5. **Local-first and private:** keys in the OS keychain, files stay local except what the user's own GPU/LLM providers need.
6. **Engine and UI are separate:** the Flutter app never contains dubbing logic; the Python engine never contains UI. They talk through one documented API (§6). Either side can change without touching the other as long as the API holds.

---

## 2. Architecture

```
┌──────────────────────── User's computer ────────────────────────┐
│  Flutter desktop app (UI)  ◄── local API (127.0.0.1 only) ──►    │
│                                Python engine (sidecar process)   │
│                                 ├─ prepare (subs, VAD, LLM script)│
│                                 ├─ assemble / remix / evaluate    │
│                                 ├─ job store (local SQLite)       │
│                                 └─ providers ──────────────┐      │
└────────────────────────────────────────────────────────────┼──────┘
                                                             ▼
                     GPU provider (local NVIDIA | Colab | Kaggle | manual)
                     LLM provider (Gemini → Groq → self-hosted/Ollama)
```

- **Repo layout (monorepo):** `engine/` (Python package from the PoC), `app/` (Flutter), `docs/` (this spec, API contract, architecture), `CLAUDE.md` at root and in each part.
- **Engine process:** started and stopped by the app; listens only on 127.0.0.1 with a random port and a per-session token. "Local API" ≠ hosted server.
- **Packaging:** the app bundles a small Python runtime (via uv); heavy ML packages are installed only on machines that run models locally (decided by the setup wizard).

---

## 3. Providers (each with automatic fallback)

| Role | Options (in fallback order) | Notes |
|---|---|---|
| Voice generation (TTS) | This computer (NVIDIA ≥ 8 GB; Apple silicon ≥ 16 GB, experimental; M7d) → Colab (user's account) → Kaggle (user's account) → **manual export/import** | IndexTTS2 today; IndexTTS-2.5 (duration control) when available |
| Separation, Whisper checks | same GPU as TTS; Mac CPU fallback for checks | |
| LLM (script, speaker judge, rewrites, names) | The user's order of Gemini, Groq, OpenRouter, OpenAI, Anthropic and any OpenAI-compatible server (Ollama / LM Studio detected); only one is needed; Gemini lite last | log which provider answered every step; free-tier limits where published, 429s handled (M7d) |

- **Manual mode is always available** (export job zip → run notebook → import results), so the app works even when automation breaks.
- **Remote GPU automation:** spike first (M2): Colab CLI with the user's account vs Kaggle API (push notebook + dataset, poll status, download output). Pick the most reliable; keep the other as fallback.
- **Quota awareness:** a local usage meter per provider (GPU hours, LLM requests) + handling of 429/503. Pre-flight estimate (§5.3).

---

## 4. Engine features (from the PoC, to keep)

- Subtitle detection (embedded/external, picks dialogue track, drops signs/songs/credits), dual-speaker split, OP/ED detection (chapters + ♪) kept original.
- Dub script by LLM: subtitle-faithful wording, length matched to Japanese voiced duration, stammers kept (TTS-friendly forms), overrides.
- Separation (RoFormer fp16 overlap2), VAD placement at Japanese voice onset, no-cut placement (trim silence only, keep 100 ms tail, shift/stretch ≤1.10×).
- **One voice per character:** Gemini attribution + audio embeddings, automatic disagreement resolution (audio rule / judge with text clues), decisions logged.
- Name glossary per series: one TTS spelling per name, Whisper-verified, best pass rate wins.
- Emotion from each original line (emo reference), timbre from the character's voice reference.
- Chunked, resumable worker; partial results; queue of several jobs per GPU session; setup timing.
- Output MKV: video copied, **English (AI dub)** audio + **English (AI dub)** subtitles as defaults, **all** original audio/subtitle tracks, chapters and fonts kept.
- Evaluator: timing, WER, leftover Japanese, voice match, consistency per character, loudness, per-scene breakdown.

---

## 5. App features

### 5.1 First-run setup wizard
- Scan OS, chip, RAM, GPU (NVIDIA VRAM / Apple Silicon), disk. Minimums (M7b): Apple silicon with macOS 13.5+, Intel Mac with macOS 12+, 64-bit Windows 10 1809+; 8 GB memory; about 10 GB free disk.
- Release builds: ask, then install Python, the engine's packages and ffmpeg into the app's own folder with progress (updated by itself when the app version changes).
- Propose a plan (local / cloud GPU / manual); show download sizes; ask permission before downloading anything.
- Collect keys (M7d: what the user wants — free cloud models / own API keys / models on this computer — then that
  provider's key or server; GPU provider) → OS keychain. Everything changeable later in Settings.

### 5.2 Library & queue
- Drag in one or many videos (any format: MKV, MP4, MOV, WebM, AVI…; any orientation incl. vertical) or **Open with** from Finder/Explorer.
- Output folder chosen by the user; clear file naming (`<name> [EN dub].mkv`).
- Background processing, keep-awake while running, notifications when done, resume after restart.

### 5.3 Pre-flight
- Before starting: speech amount, line count, estimated GPU time and LLM requests vs remaining quota → "Can dub ~20 of 60 min now; the rest resumes when quota resets / with another provider".

### 5.4 Player (Watch & review)
- media_kit (mpv). Built for any length (30 min, 2 h): the player large on the left, a resizable, hideable side
  panel on the right with tabs **Lines · Ask Kodama · Fixes (n)**; full screen; the panel hidden for plain watching.
- Seek bar: one thin tick per line (marked lines and fixes highlighted), chapters as gaps, the partial-dub marker;
  hover a tick for the line; drag across it to pick lines for a fix.
- Compact audio (speaker icon) and subtitle (captions icon) menus; keyboard: Space play/pause, ←/→ previous/next
  line, R replay line, M mark line, L Japanese ↔ English at the same moment (a "Shortcuts" popover lists them).

### 5.5 Review & fix (timeline)
- Lines tab: compact virtualised rows (time · character · English) that follow playback and keep the current
  line highlighted and in view; click a row to expand it (original subtitle, Original, Dub, Fix, Mark); search and
  a filter (character, marked, AI suggests checking). Fixes tab: the pending fixes, the estimate, "Apply fixes".
- The fix flow is called **Fix** (pencil icon); the Kodama two-arc mark is reserved for **Ask Kodama**.
- Drag a range on the seek bar (or Fix on a line) → quick fixes: **wrong voice · wrong words · too fast · cut off · wrong emotion · wrong name pronunciation · keep original** → re-dub only those lines (seconds/minutes, not hours).
- Edit text, change character, set a name's pronunciation for the series.

### 5.6 Series voice library
- Per series: characters, voice references, voice fingerprints, name spellings, overrides.
- New episode: match voices to saved characters (only on clear matches), add new ones, improve references over time.
- Auto-delete after 6 weeks unused (configurable); **Keep this series** pin.

### 5.7 Settings
- Providers and keys, quality presets, output defaults, storage used / cleanup, series library management.

---

## 6. Engine ↔ App API (contract)

Local HTTP + WebSocket on 127.0.0.1, token-protected. Versioned (`/v1`). Documented in `docs/API.md` with JSON examples; the app only uses what is documented.

- `GET /v1/system` — hardware scan, installed components, provider status.
- `POST /v1/jobs` — create job(s) from file paths + options; `GET /v1/jobs`, `GET /v1/jobs/{id}`.
- `POST /v1/jobs/{id}/start|pause|resume|cancel`.
- `GET /v1/jobs/{id}/preflight` — estimate vs quota.
- `GET /v1/jobs/{id}/lines` — script, timings, character, flags; `PATCH /v1/jobs/{id}/lines` — fixes; `POST /v1/jobs/{id}/redub` — re-dub selected lines.
- `GET /v1/series`, `PATCH /v1/series/{id}`, `DELETE /v1/series/{id}`.
- `WS /v1/events` — progress (stage, chunk, ETA), warnings, errors (code + message + suggested action), job finished.
- Job states: `queued → preparing → waiting_gpu → dubbing → assembling → evaluating → done` (+ `paused`, `failed`, `partial`).

---

## 7. Milestones (one Claude Code session each, roughly)

| # | Milestone | Done when | Status |
|---|---|---|---|
| M0 | Restructure into monorepo; CLAUDE.md files; engine CLI still works; regression test on a short clip with fake TTS | `uv run` commands and tests pass || Done 2026-12-02: `engine/` package, `app/` placeholder, CLAUDE.md files, regression test (prepare → fake worker → assemble). |
| M1 | Engine core: job model + SQLite store + state machine, provider interfaces, pre-flight estimate | jobs survive restarts; estimate printed || Done 2026-12-03: SQLite job store + state machine, event bus, provider interfaces, usage meter (`limits.json`), pre-flight estimate from single complete runs (full episode ~68 GPU min), `uv run job`. |
| M2 | Remote GPU automation spike → implement best of Colab CLI / Kaggle API + manual fallback | a job runs end-to-end without opening a notebook || Done 2026-12-03 for Colab: `--gpu colab` (official Colab CLI) ran the 1330 clip end to end without a browser (T4, setup 353 s, worker 7 min, auto-import, evaluator passed); keys go up as a separate file deleted on the GPU; `job start` re-attaches; cache copy per chunk for a lost VM; `job collect/attach`. Colab allows one GPU runtime at a time. `--gpu kaggle` built (private dataset + GPU kernel; Mac-side rewrite pass because Kaggle can't take secrets), tested with a fake GPU only; real run j_5fe4fd still queued by Kaggle. |
| M3 | Local API (`docs/API.md`) + event stream | curl can drive a full job | Done 2026-12-03: `uv run engine serve` (aiohttp, 127.0.0.1, token in `engine.json`), all §6 endpoints + WS events, series read-only stub; 1330 clip driven by curl/websocat only on Colab T4 (j_6ada80, 0.17 units measured, WER 3.9%, voice 0.48); `test_api.py` with a fake GPU. Also: Colab CLI log deleted after every call; Colab units read from the real balance. |
| M4 | Flutter shell (macOS): setup wizard, keychain, start engine, library/queue with live progress | drop video → Dub → finished file in folder | M4a done 2026-12-04: `app/` (Riverpod codegen, go_router, Dio, WS, macos_ui, sandbox off): starts/adopts/restarts/stops the engine, keys in the Keychain → new `PUT /v1/keys` (engine memory only), library/queue with live progress, pause/resume/cancel, errors + action, Finder/Open; 7 widget tests (fake API); 1330 clip dubbed from the app on Colab T4 (j_d19453, 17 min, 0.32 units, WER 3.9%, voice 0.51). M4b done 2026-12-04: setup wizard (scan → plan → keys + Colab sign-in in the app → check), full Settings (key badges + Test, GPU order with automatic fallback, output ~/Movies/AI Dub Studio, quality, storage + safe cleanup, Advanced collapsed), library (friendly titles, thumbnails, plain language, percent + time left from new `job.eta`, In progress / Finished, remove, clear finished, empty state), `tool/install_dev_app.sh`; new API: provider test, Colab sign-in, delete job, thumbnail, storage, `gpu_fallback`. |
| M5 | Player + review screen + timeline fixes + partial re-dub | fix a line in under a minute | M5a done 2026-12-04: player in the app (media_kit: AI dub / Japanese audio, subtitle tracks, chapters, partial-dub marker), review panel (every line with time, character, subtitle, dub text, evaluator flags in plain words; jump, play original / dub line alone, only flagged), fixes (text, character, keep original, a name's pronunciation for the series) collected and applied as one re-dub of only those lines in one GPU run, with the expected time incl. GPU setup; new API `/media`, `/names`, `GET /redub` estimate, evaluator flags on `/lines`; minimum window 1000×680 with every screen checked there, wide and dark (screenshot test); M4b fixes (responsive key rows, GPU toggles with status, storage check boxes, Paused once). Checked on the real engine + player (read-only); a real GPU re-dub from the app is not run yet. M5b done 2026-12-04: timeline quick fixes (lines lane above the time bar: click a moment or drag a range → Wrong voice with the top audio matches / Wrong words with "Re-adapt from subtitle" / Too fast → a shorter line / Cut off → more room + new take / Wrong emotion → new seed + wider or another clip as emotion reference / Keep original), "Describe the problem" (LLM proposals, applied only after confirmation), Undo for pending fixes, earlier versions of re-dubbed lines (listen, revert); flags with severity (strong vs "Show minor hints", voice checks against the character's own baseline: 4 of 22 lines on the 1330 clip instead of 13); re-dub estimate calibrated from real runs (`timings.json`) and the running eta counts with the same plan; Colab shows the signed-in account + Sign out; Manual shows a note instead of a quota. Worker: per-line take fixes (shipped in the job zip, no notebook change; only fixed lines get new cache keys). Not yet run on a real GPU. M5c (new-episode fixes) done 2026-12-04: speakers taken from the subtitle file's speaker names (ASS "Name") when it has them — New Challenger 24 had 40 lines "unknown"/"Announcer" because Gemini was out of quota and a fallback model guessed from text alone while the ASS file named every speaker; a speaker check warns in the app instead of failing silently; voice references only from clean lines confirmed by audio (≥ 3 s), otherwise a warning per character; AI flags no longer shown in the list or on the timeline by default: "Fix this line" says what the AI noticed in plain words and preselects the matching fix, a quiet optional filter "Lines the AI suggests checking", and Settings → "Show AI quality hints in the list" (off) for a neutral marker; Fix menu (quick fixes, edit, Describe the problem) and Describe in the timeline menu, prefilled with the time range; clip end time or seconds when adding a video; no percent while waiting for the GPU. Not yet run on a real GPU. |
| M6 | Series voice library + cleanup | episode 2 reuses episode 1's voices | Done 2026-12-04: one series across seasons (file name → known name, alias or the known series it starts with; `POST /v1/series/guess` also asks the LLM; confirm/change control when adding a video; New Challenger glossary merged into `glossary/hajime-no-ippo.json`); per-series voice library on the Mac (clean, audio-confirmed clips + embeddings, ≤ 40 s per character, added after every dub without the GPU; references chosen across episodes); new dubs ship the references and the GPU worker uses them for characters with < 4 s of their own clean speech and names unnamed voices that clearly match; "Voices" screen (series size, last use, Keep, Delete; characters with clips, reference quality, sample, warnings; rename, merge, use a different reference, name pronunciations); unused libraries deleted after 6 weeks unless kept. Built from the existing results (1330, New Challenger 24, the PoC full episode). Not yet run on a real GPU. |
| M6b | Any video (any language → English) + GPU sharing fixes | a video without English subtitles dubs | Done 2026-12-04: GPU sharing: a Colab job waits for this app's other Colab run and reuses its session (set up once) instead of falling back (fallback only when Colab itself cannot run); "Move to Colab" after 15 min in the Kaggle queue; `waiting` on every provider (badge "Waiting", no percent, no bar; also the re-dub banner); short provider notices with Details. Source detection on adding a video (`POST /v1/source`: tracks, spoken language from a 30 s mlx-whisper sample, subtitles text/image, a plan shown in the add-video card); English-only audio is explained and not dubbed; other-language text subtitles are translated by the LLM chain (timing kept); no usable subtitles → mlx-whisper on the Mac (VAD-split, the separated voice when a job has it, speakers from the voice library), quality note; the English made by the app is muxed as "English (AI)"; "Only English subtitles" mode (no dub, no GPU, every original track kept, "[EN subs]"); `audio_track` option. Checked on real files without a GPU; not yet dubbed on a GPU. |
| M6c | M6b test fixes + GPU setup speed | setup measured, faster, estimates updated | Done 2026-12-04: small length differences are filled with the original audio or cut (over 5 s still fails); the cache save is per clip and capped (the ~86 % stall); a job that failed after its GPU run starts again from its results; series from short file names ("Ippo_…"); the series glossary in machine translation + spelling fixes; the speaker warning says why Gemini was not used; queue places ("Next on Colab", "2nd in queue") and run order; Kaggle in parallel when the Colab wait is over 30 min (setting, on); optional keep-GPU 10 min and warm-up on the first fix (off, ~0.3 units / 10 min idle). Setup on a fresh T4: 350 s → 301 s (uv for audio-separator/Whisper 171 → 112–145 s, hf_xet weights, helper weights in parallel, re-dub skips the separator); IndexTTS2 on Colab torch dropped (protobuf clash, ~20 s gain); first job fixed time 541 → 470 s. Target 2–3 min not reached from a fresh VM: IndexTTS2's torch 2.8 environment (160–280 s) is the floor; warm sessions hide it. |
| M7a | Kodama rebrand + polish | the app looks and speaks like one product | Done 2026-12-04: the app is Kodama (name, window, menus, wizard, About, bundle id `io.github.<user>.kodama`, placeholder until the GitHub user is set); data migrated on first start (app-data folder renamed with a link at the old name, settings, Keychain items, output folder: files stay in ~/Movies/AI Dub Studio, new default ~/Movies/Kodama); icon from `docs/brand` (small SVG for 16–32 px); ink & vermilion accent, errors with an icon + words; wizard first screen with the mark and tagline; About (version, model/tool credits + licences, responsible use); the fix flow is "Refine" (renamed "Fix" in M8a); plain errors without paths, job ids or commands (no internet, LLM quota, Colab/Kaggle quota or signed out, low disk checked before a job, engine crash restarts once) + "Show log" (`GET /v1/jobs/{id}/log`); cancelled jobs say "Cancelled", failed and cancelled can be removed; no Voices screen (automatic library, "Saved character voices · Clear" in Settings → Advanced, the tools in Refine → Wrong voice); the Ippo series glossaries and voice libraries merged. |
| M7b | Installable on Mac and Windows, version 1.0.0 | a new user installs from the dmg without this repo | Done 2026-12-04 (Mac; Windows experimental, untested): bundle id `io.github.rahul-connect.kodama` (settings of the placeholder and AI Dub Studio builds migrate; old Keychain items deleted once the new ones read back); brand colours: ink primary buttons (paper in dark), vermilion only for the mark, the selected sidebar item, progress bars and focus rings, neutral OK states, orange/red only for problems; sidebar header; About in the app menu. Release build: one universal app (arm64 + x86_64) bundling the engine source + `uv.lock` + universal uv, ad-hoc signed, `Kodama-mac.dmg` with an Applications shortcut (`app/tool/build_release_mac.sh`); on first run the wizard checks the hardware (Apple silicon macOS 13.5+, Intel macOS 12+, Windows 10 1809+, 8 GB, 10 GB free) and, after asking, installs Python 3.12, the locked packages, ffmpeg (pinned GPL-3.0 builds by Martin Riedl / Gyan Doshi, checksum-checked, downloaded not shipped) and the Colab/Kaggle CLIs into `<app-support>/runtime` with progress; a new app build updates it by itself. Speech-to-text by platform (`stt.py`: mlx-whisper on Apple silicon, faster-whisper int8 on CPU elsewhere). Windows: Flutter target, keys via flutter_secure_storage (AES key in Credential Manager), `%APPDATA%\Kodama`, engine stop without signals + tree kill, Explorer actions, Inno Setup `Kodama-Setup-windows.exe` (`app/tool/build_release_windows.ps1`). GitHub Actions: CI (engine + app on macOS and Windows) and the tag release with fixed asset names; not run yet (no remote). |
| M7c | Opt-in GPU environment cache ("Speed up GPU setup") | later GPU runs unpack a stored environment instead of installing it | Done 2026-12-04 (Kaggle only; not measured yet): `engine/colab/env_cache.py` packs the ready environment after a normal setup (IndexTTS2 venv + uv Python + the system packages setup installs; no weights; caches, tests and docs left out) into one zstd archive keyed by Python, torch, CUDA, the IndexTTS2 commit, a requirements hash and a format number; `setup_runtime.sh` unpacks it next to the weight downloads and falls back to the normal install (then stores a new one) on any other key or error; size and free space are checked before storing. Kaggle: the archive is the output of the run that built it, attached to later runs as a kernel source (no manual steps, no Kaggle key on the GPU); Settings → "Speed up GPU setup" per provider, off by default, space used + Delete. Colab: "Not available yet" (see §8). Estimates count a stored copy as 190 s less setup (placeholder: the Kaggle measurement was stopped after 30 min in Kaggle's queue). |
| M7d | Works with the user's computer and choices | any one LLM / GPU choice works, permissions asked once, self-repair, uninstall | Part 1 done 2026-12-05 (items 1, 3, 5, 6, 7 + the wizard's LLM choice): LLM providers Gemini, Groq, OpenAI, Anthropic, OpenRouter and any OpenAI-compatible server (Ollama / LM Studio detected on this computer, "Use it"), the user's order (`GET|PUT /v1/llm`), only set-up ones are asked, published free-tier limits shown, a long 429 takes a provider out until it resets (also across jobs), local models get a quality note, Test for each; the Mac answers a GPU's rewrites with the user's providers; the AI judge (video) is skipped without Gemini. Every combination ends in plain words, never a crash: no LLM → "No language model is set up" (also before Dub), no GPU provider chosen → the library says what to set up and "Only English subtitles" still works, every GPU provider failing → the last plain error. Permissions (`docs/PERMISSIONS.md`): a Kodama screen before the first Keychain save, Colab sign-in and the first video from a protected folder, each once; a refused Keychain shows a calm notice with Try again and the Keychain Access steps and never re-prompts by itself; ad-hoc builds say "Kodama was updated" before macOS asks; the Keychain survives updates with one stable self-signed certificate (`app/tool/make_signing_cert.sh` + `signing.sh`, CI secret `MACOS_SIGN_P12`; ad hoc with a warning without it); installed Colab/Kaggle tools are no longer reinstalled on updates (their Keychain item stays trusted); `folder_denied` with System Settings steps. Self-repair: the app checks its runtime (version record, Python, engine, ffmpeg/ffprobe) on every start → "Repair" (asks, reinstalls, continues) instead of a failed start; the engine checks ffmpeg, the VAD model and its folders (`GET /v1/health`, `POST /v1/repair`), missing models download by themselves when used. Uninstall: Settings → Advanced → "Uninstall Kodama…" lists and removes the runtime, data, Keychain items, helper models, the Kaggle stored copy and the Colab sign-in, then quits (dubbed videos stay); the Windows uninstaller runs the same code (`Kodama.exe --uninstall`); README note for Mac. Part 2 done 2026-12-05 (items 2, 4, the rest of 8): GPU provider "This computer" (`local`, old id `local_nvidia`) offered only when the engine's hardware check passes — Windows/Linux NVIDIA with ≥ 8 GB (CUDA), Apple silicon with ≥ 16 GB (MPS, experimental, slow); otherwise one plain line why (the 8 GB M1: "This Mac has 8 GB of memory; …"); the voice tools (PyTorch, IndexTTS2 + weights, separator, Whisper; ~11–14 GB) download only after an explainer with sizes, with progress, Remove in Settings, into `<app-data>/local_gpu` (never the engine's env); a run is driven like a remote one (`dubpoc.local_run`, own process, re-attached by pid, partial results, fallback) — not run on real hardware yet. Never forced: the user orders This computer / Colab / Kaggle / Manual. Pre-flight with the language models' limits (requests and tokens per day and minute, published free tiers or `limits.json` `llm_limits`, tokens estimated per step, out-of-quota providers until their reset) next to the GPU quota: "About 15 of 23 min can be dubbed today; the rest continues automatically after 01:00", shown on the job; a job stopped by a quota (LLM or GPU, no fallback) waits instead of failing (`resume_at`; partial results stay watchable) and the engine continues it after the reset (Gemini: midnight Pacific; others midnight UTC; Kaggle Monday, Colab the 1st) with a `resumed` event and a macOS notification (asked once after the first Dub, explained first; also "Dub finished"). Wizard defaults from the hardware check: the suggested GPU order (an NVIDIA PC: This PC first; Apple silicon ≥ 16 GB: Colab first, This Mac offered; else Colab) and language-model choice (free cloud keys; models on this computer greyed out under 16 GB) with a plain sentence why, applied once on the first run, all changeable. Fixes from testing done 2026-12-05 (no new features): a file name with spaces (e.g. "[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6]") ended "Done" without a file — the runner read the "Wrote output/…" path only up to the first space; paths are now read to their suffix, no user file name is ever used as a glob pattern, the output folder is created, a job is `done` only with its file (else `output_missing` / `output_folder`, Try again re-assembles from the GPU results), a `done` job without its file is delivered on engine start from the MKV assemble wrote (the Grand Blue clip was finished this way, no GPU run), `output_exists` on jobs → "File missing" (orange) with Show log + "Locate file…" (`POST /v1/jobs/{id}/output`); the dubs in ~/Movies/AI Dub Studio move once into ~/Movies/Kodama when that was the user's folder (`POST /v1/output/move`, jobs re-pointed, the empty old folder removed). Engine status dot (sidebar + Settings → Engine): green "Engine running" (green only here), orange "Engine starting…", red "Engine stopped · Restart"; colour rules: blue = working (Dubbing, Waiting), grey = done / nothing to report, orange = warning, red = failed, vermilion = brand only. About: what Kodama does, Why Kodama, Your data, Responsible use, links (Website · GitHub · Report a problem · Licence), Acknowledgements (the full credits/licence list), "Made by Rahul Agarwal". Settings in tabs General · AI services · Storage · Advanced; language models show the set-up providers (1st/2nd/3rd) + "Add another provider", a provider without a key is never ticked, a pasted key is saved once its Test works (no Save keys button); developer fields only in development builds. Job titles cleaned of release tags ("Grand Blue · S01E01"), the file name on hover. |
| M8a | Watch & review redesign + fewer LLM requests | a 2 h episode is easy to watch and fix; one clip spends few free LLM requests | Done 2026-12-05 (no new AI features): player left, side panel right (resizable, hideable; tabs Lines · Ask Kodama placeholder · Fixes (n)), full screen; compact virtualised line rows that follow playback (click to expand: original subtitle, Original, Dub, Fix, Mark), search + filter (character, marked, AI suggests checking); seek bar with one tick per line (marked / fixes highlighted, chapters, hover text) replacing the line-block lane, a drag opens the fix menu, a click seeks; shortcuts Space, ←/→, R, M, L with a popover; marks kept per job on this Mac. "Refine" is "Fix" everywhere (pencil icon; the Kodama mark only for Ask Kodama). One button system: primary (ink), secondary (subtle bordered), tertiary (text / icon with tooltip), same heights, hover + pressed, real icons instead of "▶" (Watch & review, Library, Settings). Friendly speaker warning: plain words, the technical ones behind "Details"; for Gemini's daily quota the reset in local time, and after it the engine names the speakers by itself (prepares the finished job again on the Mac, once) and the lines whose voice changes come back as pending fixes with the usual estimate (`speakers.named_again`, API). LLM requests: a Gemini model that ran out of its free daily quota is remembered until the reset across jobs, handed to the GPU worker (`lines.json` `llm_out`) and the evaluator's AI judge (now metered) instead of being asked and failing again; a round failed only on quota is not repeated; the name list sends only lines that can hold a name and asks flash-lite first; the word-range repair runs only for lines off by more than one word. Per 80 s clip (prepare, fake providers): Gemini OK 4 → 4 (already one batched request per step); Gemini out of quota: 1st clip 6 → 6, next clip 5 → 3 (no failed Gemini requests), New Challenger 24 7 → 5 (name list 3 Groq → 1 flash-lite), next clip 4 → 2; GPU worker and AI judge: 2 failed requests per chunk / up to 12 per evaluation → 0 on a quota day. Also fixed: the engine's background loop (auto-resume after a quota reset) used the main thread's database connection from a worker thread and always failed. |
| M8b | Small fixes from testing | long videos, moved dubs and odd lines never break a job | Done 2026-12-10 (no new features): all keys in ONE Keychain item (macOS asks at most once; the old items moved, then deleted after a read-back); full screen is only the video (controls fade, Esc exits); tooltips right next to their button; old jobs' speaker warnings in plain words; errors without URLs, paths or flags (`details` behind "Details"); "Remove" says the file stays. Moved dubs: macOS bookmark per output, Windows file ID; in the Trash → "Video deleted" + Remove, only a lost one → "Locate file…". Every dubbed MKV has a hidden `KODAMA_JOB` tag: dropping it again reconnects it (Watch & review / Fix), "Prepare again" when its cache was cleared. Videos of any length: parts of 10–25 min / ~60 MB (lossless audio is ~4.5 MB/min, so a 2 h video is ~9 parts of ~13 min; the 107 MB Digimon zip → 2 parts of ~56 + 51 MB), cut at a pause, uploaded to Colab in 8 MB pieces with retry and resume (the "https:/" came from our own path scrubber), processed in order, one Colab session handed from part to part, finished parts never redone, partial results watchable, remote names `<job id>_pNN` only; pre-flight shows parts and Colab units; Try again after a failed upload does not prepare again. Language: VAD speech samples across the video (OP/ED skipped) and a vote; the tag is a hint; English blocks only when clearly English; "Audio: … ▾", "Dub anyway", "Dubbing: Japanese (track 1) → English · Other audio kept: …" with a track menu. Reliability: a line that fails (error, empty, silent, NaN; the Haikyuu `fit_error` ZeroDivisionError) is retried once with another seed, then keeps the original audio and is listed "Couldn't dub this line" in Fixes; Mac steps survive odd subtitles. Worker + `remote_job.sh` changed (ship in the job zip; notebook unchanged; no cache-key change). |
| M7 | Polish: notifications, keep-awake, Developer ID signing + notarization; Windows tested on a real PC | a non-developer can install and use it | |

Status rule: one status line per milestone here; no separate report files. Chat summaries stay short.

**Later (v2):** quality-check & feedback agents (Reflection/critic, ReAct tool use, supervisor-worker), watch-while-dubbing, subtitles-only mode (Whisper + LLM), other target languages (language → TTS engine map), self-hosted LLM on Colab, emotion-match score, auto-update, website/download page.

**Not planned:** Kokoro "basic mode" (would undermine the core promise; revisit only with a clear quality disclaimer).

---

## 8. Known issues / backlog

- Name pronunciation sometimes inconsistent (e.g. Aoki, Makunouchi); respellings can be worse than plain names → per-series pronunciation editor + stricter rule (keep plain spelling unless a respelling is clearly better).
- Timing in noisy scenes (crowd/arena): VAD misses Japanese onset → better VAD on separated vocals, IndexTTS-2.5 duration control.
- LLM free-tier overloads → provider fallback (done: Groq); self-hosted later.
- v2: Kodama's own Google sign-in (own OAuth client, `drive.file` only) instead of borrowing the Colab CLI's sign-in, before wider public use. It would also enable the Colab half of "Speed up GPU setup" (M7c): checked in M7c, Colab's Drive mount (`colab drivemount`) asks for a browser OK on every new runtime, and the Colab CLI's sign-in cannot use the Drive API (its Google project has the Drive API switched off: 403 accessNotConfigured), so a copy on Drive cannot be used unattended today. `env_cache.py` already works with any folder.
- "Speed up GPU setup" on Kaggle has not run on a real Kaggle GPU yet and is not measured (normal vs first and second run from the stored copy): the M7c measurement stopped after 30 min in Kaggle's GPU queue; the estimates use a 190 s placeholder saving. Later maybe one public archive for all users.
- Ippo's voice match fails on shouted lines (0.36 vs 0.6 needed).
- Add the new names found in a clip to the series glossary.
- Kaggle in parallel is not yet tested on a real run.
- v2: watch while dubbing, AI agents, auto-update.
- About's links point at github.com/rahul-connect/kodama (not pushed yet); the repo has no LICENSE file yet, so "Licence" leads nowhere until one is added.
- "This computer" (M7d) has not run on a real NVIDIA PC or a 16 GB Apple silicon Mac yet: the install commands (uv venv, PyTorch cu128 / MPS, IndexTTS2 from GitHub main, audio-separator, faster-whisper, the weights) and MPS in IndexTTS2 need a check on real hardware; Windows needs no bash (the run is Python).
- Keychain signing: the stable certificate is made on this Mac ("Kodama Local Signing"; builds use it), not yet in the repo secrets (CI builds stay ad hoc until `MACOS_SIGN_P12` is set).
- Notifications on Windows (M7 polish); tokens used today are estimated from requests (providers do not all report them).
- media_kit's plugins don't support Swift Package Manager yet (Flutter prints a warning on every macOS build): recheck when upgrading Flutter, before CocoaPods support is dropped.

---

## 9. Working rules for Claude Code

- Read `CLAUDE.md` and the relevant section of this spec first; work on **one milestone per session**.
- Don't change the API contract without updating `docs/API.md` and both sides.
- Engine changes must keep the regression test and evaluator passing.
- Commit at the end of every milestone (one commit, after the tests pass and the §7 status line is updated).
- Keep summaries short; put long outputs in files.

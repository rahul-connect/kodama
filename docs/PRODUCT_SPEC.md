# PRODUCT_SPEC — Kodama 1.0.0

A desktop app (macOS first, Windows next) that dubs a user's own video files into English with AI voices that keep each original character's **voice** and **emotion**, timed to the original speech. Everything runs on the user's machine or on GPU accounts the user owns. No hosted server, no database in the cloud.

This spec describes Kodama v1 (1.0.0) as it is. It grew out of a proof of concept (`docs/POC_SPEC.md`); how it got here, milestone by milestone, is in `docs/HISTORY.md`.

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
  hover a tick for the line; click or drag to seek (fixes start from a line's Fix menu).
- Compact audio (speaker icon) and subtitle (captions icon) menus; keyboard: Space play/pause, ←/→ previous/next
  line, R replay line, M mark line, L Japanese ↔ English at the same moment (a "Shortcuts" popover lists them).

### 5.5 Review & fix (timeline)
- Lines tab: compact virtualised rows (time · character · English) that follow playback and keep the current
  line highlighted and in view; click a row to expand it (original subtitle, Original, Dub, Fix, Mark); search and
  a filter (character, marked, AI suggests checking). Fixes tab: the pending fixes, the estimate, "Apply fixes".
- The fix flow is called **Fix** (pencil icon); the Kodama two-arc mark is reserved for **Ask Kodama**.
- Fix on a line → quick fixes: **wrong voice · wrong words · too fast · cut off · wrong emotion · wrong name pronunciation · keep original** → re-dub only those lines (seconds/minutes, not hours).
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

What each finished milestone built, tested and left open is in [`HISTORY.md`](HISTORY.md). v1 is **1.0.0** and in
feature freeze: new ideas go to [`ROADMAP.md`](ROADMAP.md).

| # | Milestone | Status |
|---|---|---|
| M0 | Restructure into monorepo; CLAUDE.md files; engine CLI still works; regression test on a short clip with fake TTS | Done 2026-12-02 |
| M1 | Engine core: job model + SQLite store + state machine, provider interfaces, pre-flight estimate | Done 2026-12-03 |
| M2 | Remote GPU automation spike → implement best of Colab CLI / Kaggle API + manual fallback | Done 2026-12-03 (Colab; Kaggle followed) |
| M3 | Local API (`docs/API.md`) + event stream | Done 2026-12-03 |
| M4 | Flutter shell (macOS): setup wizard, keychain, start engine, library/queue with live progress | Done 2026-12-04 |
| M5 | Player + review screen + timeline fixes + partial re-dub | Done 2026-12-04 |
| M6 | Series voice library + cleanup | Done 2026-12-04 |
| M6b | Any video (any language → English) + GPU sharing fixes | Done 2026-12-04 |
| M6c | M6b test fixes + GPU setup speed | Done 2026-12-04 |
| M7a | Kodama rebrand + polish | Done 2026-12-04 |
| M7b | Installable on Mac and Windows, version 1.0.0 | Done 2026-12-04 |
| M7c | Opt-in GPU environment cache ("Speed up GPU setup") | Done 2026-12-04 |
| M7d | Works with the user's computer and choices | Done 2026-12-05 |
| M8a | Watch & review redesign + fewer LLM requests | Done 2026-12-05 |
| M8b | Small fixes from testing | Done 2026-12-10 |
| M8c | App lifecycle and resilience | Done 2026-12-10 |
| M7e | Model quality, translation style, troubleshooting, roadmap | Done 2026-12-11 |
| v1 final | Final v1 fixes, then feature freeze (new ideas → `ROADMAP.md`) | Done 2026-12-11 |
| M8a (release) | Prepare the repo for its first public push | Done 2026-12-11 |
| M8b (release) | README, website and release builds | Done 2026-12-11 (not pushed; workflows not run yet) |
| M7 | Polish: notifications, keep-awake, Developer ID signing + notarization; Windows tested on a real PC | Open: Developer ID signing + notarization, Windows on a real PC |

Status rule: one short status line per milestone here, the details in `HISTORY.md`; no separate report files. Chat summaries stay short.

**Later (v2):** quality-check & feedback agents (Reflection/critic, ReAct tool use, supervisor-worker), watch-while-dubbing, subtitles-only mode (Whisper + LLM), other target languages (language → TTS engine map), self-hosted LLM on Colab, emotion-match score, auto-update, website/download page.

**Not planned:** Kokoro "basic mode" (would undermine the core promise; revisit only with a clear quality disclaimer).

---

## 8. Known issues / backlog

The plan after v1 is in [`ROADMAP.md`](ROADMAP.md); this list is known issues and small backlog items.

- Name pronunciation sometimes inconsistent (e.g. some Japanese surnames); respellings can be worse than plain names → per-series pronunciation editor + stricter rule (keep plain spelling unless a respelling is clearly better).
- Timing in noisy scenes (crowd/arena): VAD misses Japanese onset → better VAD on separated vocals, IndexTTS-2.5 duration control.
- LLM free-tier overloads → provider fallback (done: Groq); self-hosted later.
- v2: Kodama's own Google sign-in (own OAuth client, `drive.file` only) instead of borrowing the Colab CLI's sign-in, before wider public use. It would also enable the Colab half of "Speed up GPU setup" (M7c): checked in M7c, Colab's Drive mount (`colab drivemount`) asks for a browser OK on every new runtime, and the Colab CLI's sign-in cannot use the Drive API (its Google project has the Drive API switched off: 403 accessNotConfigured), so a copy on Drive cannot be used unattended today. `env_cache.py` already works with any folder.
- "Speed up GPU setup" on Kaggle has not run on a real Kaggle GPU yet and is not measured (normal vs first and second run from the stored copy): the M7c measurement stopped after 30 min in Kaggle's GPU queue; the estimates use a 190 s placeholder saving. Later maybe one public archive for all users.
- One main character's voice match fails on shouted lines (0.36 vs 0.6 needed).
- Add the new names found in a clip to the series glossary.
- Kaggle in parallel is not yet tested on a real run.
- Everything planned after v1 (v2, Studio mode, later ideas, known weak spots, what was dropped): `docs/ROADMAP.md`.
- About's links point at github.com/rahul-connect/kodama (not pushed yet).
- "This computer" (M7d) has not run on a real NVIDIA PC or a 16 GB Apple silicon Mac yet: the install commands (uv venv, PyTorch cu128 / MPS, IndexTTS2 from GitHub main, audio-separator, faster-whisper, the weights) and MPS in IndexTTS2 need a check on real hardware; Windows needs no bash (the run is Python).
- Keychain signing: the stable certificate is made once per Mac ("Kodama Local Signing"; local builds use it). The GitHub release builds are ad hoc (no secrets in CI), so the Keychain asks once after each update.
- Notifications on Windows (M7 polish); tokens used today are estimated from requests (providers do not all report them).
- media_kit's plugins don't support Swift Package Manager yet (Flutter prints a warning on every macOS build): recheck when upgrading Flutter, before CocoaPods support is dropped.

---

## 9. Working rules for Claude Code

- Read `CLAUDE.md` and the relevant section of this spec first; work on **one milestone per session**.
- Don't change the API contract without updating `docs/API.md` and both sides.
- Engine changes must keep the regression test and evaluator passing.
- Commit at the end of every milestone (one commit, after the tests pass and the §7 status line is updated).
- Keep summaries short; put long outputs in files.

# engine/ — Python dubbing engine (package `dubpoc`)

User-facing docs, design notes and every rule learned in the PoC are in `engine/README.md`.
Read the section you touch before you change behaviour.

## Pipeline

```
[Mac]  uv run prepare   video + subtitles -> work/clips/<clip>/ + output/<clip>_job.zip
[GPU]  engine/colab/colab_worker.py (Colab notebook engine/colab/dub_generate.ipynb)
       job zip -> separation, IndexTTS2, Whisper checks, mix -> <clip>_results.zip
[Mac]  uv run assemble  results zip -> output/<clip>_dubbed.mkv (+ glossary/rewrites merged back)
[Mac]  uv run evaluate  dubbed MKV -> output/eval/ (timing, WER, voice match, consistency); jobs: work/clips/<clip>/eval/
```

## Where things live

| Path | What |
|---|---|
| `src/dubpoc/paths.py` | `ENGINE_ROOT`, `COLAB_DIR`, `DATA_ROOT`. Data is the repo root unless `$DUBPOC_DATA_ROOT` is set. Use these, never `__file__` arithmetic. |
| `src/dubpoc/prepare.py` | Step 1 CLI: subtitles, OP/ED, VAD targets, LLM script, names, speakers, job zip. |
| `src/dubpoc/llm.py` | The **only** way to call an LLM: `llm.ask(step, items, render, schema, ...)`, with fallback Gemini best → Gemini second → Groq → flash-lite. Every answer is logged. |
| `src/dubpoc/adapt.py`, `characters.py`, `glossary.py`, `speaker_resolve.py` | Dub script, speaker attribution, name glossary, speaker disagreements. All cached in `work/cache/`. Speakers named by the subtitle file (`subtitles.speaker_name`: ASS "Name" → `sub_speaker`) win over any guess (`character_confidence: "subtitles"`); `characters.check` → `lines.json["speakers"]` with a warning when speakers could not be identified (shown by `/lines`). |
| `src/dubpoc/assemble.py`, `mux.py`, `dubsubs.py` | Step 3: join the chunks, AI dub subtitles, mux (video copied, all original tracks kept). |
| `src/dubpoc/evaluate.py`, `evalaudio.py`, `evaljudge.py` | Evaluator. |
| `src/dubpoc/remix.py`, `speakers.py` | Re-mix from a results cache; manual speaker override tool. |
| `src/dubpoc/core/` | M1 job engine: `states.py` (allowed transitions), `store.py` (SQLite job store in the app-data folder: jobs, history, events, usage), `events.py` (in-process event bus with the API's event shapes), `usage.py` (LLM requests/day, GPU hours/week+month, editable `limits.json`), `preflight.py` (GPU/LLM estimate from earlier reports), `runner.py` (drives a job by running the commands as subprocesses), `appdata.py`. |
| `src/dubpoc/providers/` | `llm.py` (LLMProvider over the `llm.py` chain), `gpu.py` (GPUProvider registry: `manual`; `local_nvidia` is a stub failing with `provider_not_implemented`), `remote.py` (M2: `colab` through the official Colab CLI, `kaggle` through the Kaggle CLI; the runner's `do_remote` starts, polls, fetches, imports, releases). |
| `src/dubpoc/rewrite_requests.py` | Kaggle has no keys on the GPU: the Mac answers the worker's `rewrite_requests`, and a second cached GPU run regenerates only those lines. |
| `src/dubpoc/server.py`, `enginecli.py` | M3 API (`uv run engine serve`, aiohttp): routes of `docs/API.md`, jobs in threads, WS event fan-out, `engine.json` with port + token, clean shutdown, re-attach of remote runs on start. |
| `src/dubpoc/core/keys.py` | `GET/PUT /v1/keys`: keys handed over by the app, kept in `os.environ` of the engine process only (steps inherit them; they win over `.env`); the API returns only where each key comes from. |
| `src/dubpoc/core/progress.py`, `storage.py`, `setup.py` | M4b: `job.eta` (percent + time left from stage sizes and the pre-flight), `/v1/storage` usage + safe cleanup (never dubbed videos, the dub cache, or anything of an unfinished job), `/v1/providers/{id}/test` and the Colab sign-in flow (URL → pasted code; the CLI log is deleted after every call). GPU fallback (`options.gpu_fallback`) is `Runner.fallback`. |
| `src/dubpoc/core/review.py` | M5: `/media` (ffprobe: tracks, chapters, `line_offset_s` = the MKV lead-in, partial `dub_end_s`), evaluator flags on `/lines` (from the clip's `eval/metrics.json`), `/names` (spelling per series in `glossary/`; the user's spelling has status `"user"`, never re-voted by `choose_spellings` or overwritten by `merge_updates`), the re-dub estimate (setup + model loads + chosen lines + Mac steps from the job's own history). |
| `src/dubpoc/core/quickfix.py`, `versions.py`, `timings.py`, `colab_account.py` | M5b: who a line sounds like (speaker embeddings vs the voice banks), re-adapt a line (subtitle / shorter) and "describe the problem" → proposed fixes (LLM through `llm.ask`, nothing saved); earlier versions of re-dubbed lines (`work/clips/<clip>/versions/`, revert = a pending fix); real run times per state + per line in `<app-data>/timings.json` for the calibrated re-dub estimate; the signed-in Colab account / sign out (the CLI's own Python reads the keyring; the token never leaves it). Flag severity (`flags` strong, `hints` minor, voice checks vs the character's own baseline) is `review.line_flags`. |
| `src/dubpoc/core/series.py`, `voicelib.py` | M6: series across seasons (`glossary.series_for` / `use_series` / aliases; `guess` asks the LLM through a replaceable `ASK`), the series voice library in `<app-data>/voices/<series>/` (`add_clip` after every dub from the clip's 16 kHz vocals, cross-episode references, rename / merge / pick, `ship` → `job/library/` for the worker, cleanup after 6 weeks unless kept). The worker uses a library reference for characters with < 4 s of own clean speech and names unnamed voices by embedding (`colab_worker.load_library`, `name_by_library`); the voicebank cache ident changes only when a library is shipped. |
| `src/dubpoc/source.py`, `core/colab_share.py` | M6b: `probe` (tracks, spoken language through a replaceable `DETECT`, subtitle kinds, the plan for `POST /v1/source`), `translate_subs` / `transcribe` (`TRANSCRIBE` and `speech_chunks` replaceable; `tests/fake_llm_run.py` swaps them and answers the `_Lines` translation). `colab_share`: one Colab session for this app's jobs (a busy Colab is waited for, not a fallback reason; a finishing run hands its session over; "Move to Colab" offer). M6c: the Colab line is first come, first served (`line`, `place` → `job.queue` "Next on Colab" / "2nd in queue", `expected_wait`, `run_orders` in server.py → `job.run_order`); `kaggle_parallel` (`go_parallel`: wait > 30 min, video ≥ 5 min, Kaggle set up and free → the job runs on Kaggle at the same time); GPU settings in `<app-data>/gpu_settings.json` (`keep_after_min` keeps a finished session as a "warm" one, `warmup_on_fix` → `POST /v1/gpu/warmup` = `ColabGPU.warmup`: a session that only runs `setup_runtime.sh`; a job waits for a warm-up instead of opening its own runtime). |
| `src/dubpoc/stt.py`, `runtime_setup.py` | M7b: speech-to-text by platform (mlx-whisper on Apple silicon, faster-whisper int8 on the CPU on Intel Macs and Windows; same results dict; `$DUBPOC_STT` overrides); every Whisper call (`source`, `evalaudio`) goes through it. `python -m dubpoc.runtime_setup ffmpeg <dir>`: the pinned, checksum-checked ffmpeg download a release app runs during its first-run install. |
| `src/dubpoc/core/gpu_cache.py`, `colab/env_cache.py` | M7c "Speed up GPU setup" (opt-in, off): one zstd archive of the ready GPU environment (IndexTTS2 venv + uv Python + the system packages setup installs; no weights, no caches/tests/docs), keyed by Python, torch, CUDA, the IndexTTS2 commit, a requirements hash and `env_cache.FORMAT`. `setup_runtime.sh` restores it next to the weight downloads (`ENV_CACHE_IN`), falls back to the normal install on any other key or error, and stores a new one in the background after a normal install (`ENV_CACHE_OUT`; size and free space checked first). Kaggle only: the archive is the output of the run that built it, attached to later runs as a kernel source (a job whose own notebook holds it runs as `<slug>-b`; the run waits for the save before it ends; `fetch` records it). Colab: "not available yet" (Drive needs a browser OK on every new runtime and the Colab CLI sign-in cannot use the Drive API; needs Kodama's own Google sign-in, PRODUCT_SPEC §8). State in `<app-data>/gpu_cache.json`; a stored copy shortens the pre-flight setup time (`preflight.speed_for(..., provider)`). Tests: `tests/test_m7c.py`. |
| `src/dubpoc/llm_providers.py`, `core/health.py` | M7d: LLM provider registry (Gemini, Groq, OpenAI, Anthropic, OpenRouter, any OpenAI-compatible server; published free-tier limits, local quality note), the user's order / off / models in `<app-data>/llm_settings.json` (`GET\|PUT /v1/llm`), HTTP clients (OpenAI json_schema → json_object fallback, Anthropic forced tool), 429: ≤ 60 s waited, longer → `QuotaOut` saved in `<app-data>/llm_quota.json` until reset, Ollama / LM Studio detection (`/v1/llm/local`). `llm.chain()` follows that order; nothing set up → `LLM_NONE` ("No language model is set up"). `health.check()` / `repair()`: ffmpeg, the VAD model, writable folders (`/v1/health`, `/v1/repair`). Tests: `tests/test_m7d.py`. |
| `src/dubpoc/core/service.py` | What the CLI and the API share: create a job, ready-to-start, lines get/patch (fixes saved as `"by": "app"` id rules in the clip's `overrides.json`), system scan. |
| `src/dubpoc/jobcli.py` | `uv run job create/list/status/start/pause/resume/cancel/estimate/import-results/usage`. |
| `colab/remote_job.sh` | What a remote GPU runs (shipped in the job zip): unpack, `setup_runtime.sh`, worker; writes `<out>/remote_state`; reads keys from `/content/.dubpoc_keys` and deletes it. |
| `colab/` | GPU worker and the helpers it shares with the Mac (`vad.py`, `speaker_embed.py`, `tts_text.py`, `names_check.py`, `groq_rest.py`, `pack_results.py`, `placement.py`). Stdlib + numpy only on the Mac side. Every file `prepare` copies into the job zip is listed in `prepare.py`. |
| `tests/` | `test_pipeline.py` (regression), `test_jobs.py` (state machine, store, events, usage, providers), `test_estimate.py`, `test_job_cli.py` (job lifecycle through the CLI), `test_api.py` (the API with a fake GPU: full job + WS events, lines, redub, errors, restart), `test_setup_api.py` (remove job, thumbnail, eta, storage cleanup, provider tests, Colab sign-in with a fake CLI, GPU fallback), `test_review_api.py` (media, evaluator flags + severity, names, calibrated estimate + eta plan, re-dub of fixed lines + a renamed name in one run), `test_quickfix_api.py` (take fixes, voice matches, re-adapt, describe, versions + revert, worker cache keys), `test_speakers.py` (ASS speaker names, speaker check, clean + audio-confirmed voice references, `/lines` speakers/voices), `test_series.py` (series across seasons, glossary merge, LLM guess, voice library: clips, references, worker use, rename/merge/pick, cleanup, the series API), `test_source.py` (M6b: detection, plans, translated / transcribed / English-only / second audio track / subtitles-only on generated MKVs, `POST /v1/source`, a subtitles-only job), `test_gpu_share.py` (a second Colab job waits and reuses the session, short fallback notice, Move to Colab; M6c: places + run order, expected wait, Kaggle in parallel, keep after a job, waiting for a warm-up, GPU settings), `test_m7b.py` (backend by platform, faster-whisper results format, ffmpeg download + checksum), `test_m6b_fixes.py` (length differences padded / cut, retry from GPU results, short series titles, the glossary in machine translation, why Gemini was not used), `test_remote.py` (remote providers with a fake GPU: run, pause/re-attach, lost VM, Kaggle rewrite pass, error mapping), `fake_llm_run.py` (offline LLM), `fake_worker.py` (fake TTS producing the real results format). |

## Run and test

Run everything from the **repo root**: `uv run <command>` and `uv run pytest`.
- `pytest` builds a 12 s MKV, runs `prepare` with the fake LLM, runs the fake worker, runs
  `assemble`, and checks the MKV's tracks, flags, chapters, attachments, dub audio and dub
  subtitles. It uses a temporary `DUBPOC_DATA_ROOT`, so real data is never touched. It needs
  ffmpeg and the Silero VAD model (downloaded once to `~/.cache/dubpoc/models`).
- The real worker needs a GPU (IndexTTS2, audio-separator). It cannot run on the Mac, so the
  fake worker stands in for it. If the results format changes (`report.json`, `chunks/`,
  `pack_results.py`), change `tests/fake_worker.py` with it.

## Job store and app data

- The job store and usage meter are `jobs.db` in the app-data folder: `~/Library/Application Support/Kodama/` on
  macOS, `%APPDATA%\Kodama\` on Windows (M7a: an old `AIDubStudio` folder is renamed once and a link is left at the old name). `$AIDUB_HOME` overrides it; tests always set it. Step logs are in `logs/<job>.log`.
- Change a job's state only with `Store.transition` (or pause/resume/cancel). Never write `state` directly.
- Every LLM request (answered or failed) is metered by `llm.ask` through `core.usage.record_llm`.
- `$DUBPOC_STEP_RUNNER` makes the runner run steps through another script; the tests use `tests/fake_llm_run.py`.
- Remote GPUs (M2): `colab` needs `uv tool install google-colab-cli` and a one-time `colab sessions` login (all boxes ticked); `kaggle` needs `uv tool install 'kaggle>=1.8' --with six` and `KAGGLE_API_TOKEN` in `.env`. Tests set `AIDUB_NO_REMOTE_TOOLS=1` (conftest), so no test can reach a real account. The remote handle lives in `job.progress["remote"]`; `job start` re-attaches.

## Rules

- API errors and events go through `core.events.public_error` / `plain` (M7a): no file paths, job ids or `uv run …` commands, app wording for no internet, LLM quota, GPU quota / signed out, low disk (`runner.low_disk`, checked before a job starts). The CLI keeps the full text; `GET /v1/jobs/{id}/log` gives the step log. Tests: `tests/test_m7a.py`.

- The engine exposes itself to the app only through `docs/API.md` (M3, `server.py`). Change that file first. No UI code here.
- Per-line take fixes (`take_seed`, `emo_wide`, `emo_ref_line`, `room_s`: `colab_worker.TAKE_KEYS`) enter a line's
  and its chunk's cache key only when set, so other lines stay cached. Keep it that way.
- Changing anything that goes into a job's cache keys (worker `CACHE_VERSION`, placement
  `VERSION`, voice settings) regenerates every line on the next GPU run. Say so when you do it.
- Notebook (`colab/dub_generate.ipynb`) changes must be re-uploaded by the user to Colab. Say
  so explicitly when it changes.
- No PyTorch in the Mac environment. Keys never go into job zips, command lines or remote logs (Colab: a separate uploaded key file; Kaggle: no keys on the GPU at all).

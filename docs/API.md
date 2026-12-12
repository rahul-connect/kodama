# Engine ↔ App API — v1

**Status:** implemented in milestone M3 (`engine/src/kodama_engine/server.py`, tests in
`engine/tests/test_api.py`). This file is the **only** interface between `engine/` and `app/`:
the app uses nothing that is not written here, and the engine never assumes anything about
the UI. To change the contract, update this file first, then both sides (PRODUCT_SPEC §1.6, §6).
The examples below are real responses (some long fields shortened with `…`).

## Start, find, stop

```bash
uv run engine serve            # 127.0.0.1 only, a random free port (--port N to pick one)
```
- The engine prints one JSON line on stdout and writes the same object to
  `<app-data>/engine.json` (mode 600; macOS: `~/Library/Application Support/Kodama/`, Windows: `%APPDATA%\Kodama\`):
  `{"api": "v1", "port": 51367, "token": "<random, new every start>", "pid": 67291, "url": "http://127.0.0.1:51367/v1"}`
- Stop it with `POST /v1/shutdown`, SIGTERM or Ctrl-C. It prints `{"event": "stopping"}` then
  `{"event": "stopped"}` and removes `engine.json`.
- Shutdown stops local steps (prepare, assemble, evaluate); their jobs become `paused`, and resume
  redoes that step. A remote GPU run (Colab/Kaggle) goes on. On the next start the engine
  re-attaches to it by itself. Jobs and their state are in the job store and survive restarts.

## Transport and auth

- HTTP + one WebSocket, on `127.0.0.1` only. All paths start with `/v1`. Bodies are JSON (UTF-8).
- Every HTTP request sends `Authorization: Bearer <token>`. A missing or wrong token gets 401.
- The WebSocket takes the same header, or `{"token": "..."}` as its first message.
- Times in lines are seconds from the start of the clip. Timestamps are ISO 8601 UTC
  (`created_at`) or Unix seconds (`ts` in events).

```bash
E=~/Library/Application\ Support/Kodama/engine.json
B=$(jq -r .url "$E"); A="Authorization: Bearer $(jq -r .token "$E")"
curl -H "$A" $B/jobs
websocat -n ws://127.0.0.1:$(jq -r .port "$E")/v1/events -H "$A"     # URL before -H
```

## Errors

Every error, in a response or an event, has the same shape. The `action` is a plain sentence
telling the user what to do. The app shows it as-is.

```json
{"error": {"code": "invalid_transition", "message": "job j_88abe4: cannot go from queued to queued",
           "action": "Check the job's state first (GET /v1/jobs/{id})."}}
```

| HTTP | Codes |
|---|---|
| 400 | `bad_json`, `bad_request`, `bad_key`, `bad_option`, `bad_field`, `video_missing`, `unknown_provider`, `line_not_found`, `bad_name`, `not_prepared`, GPU provider errors |
| 401 | `unauthorized` |
| 404 | `job_not_found`, `not_found`, `no_output`, `line_not_found` (in `/lines/{line}/…` paths), `version_not_found` |
| 409 | `invalid_transition`, `job_busy` |
| 501 | `not_implemented` (series editing, M6) |
| 503 | `llm_unavailable` (no language model answered a quick fix) |
| 500 | `internal_error` (details in `<app-data>/logs/engine.log`) |

Errors as the API returns them (responses, `job.error`, `error` events) are in plain words for the app (M7a): no
file paths, job ids or commands (the CLI prints the full text; the job's log has every detail, see
`GET /v1/jobs/{id}/log`). These say what happened and what to do in the app's words: `no_internet`, `llm_quota`
(the free Gemini/Groq requests are used up), `llm_unavailable`, `llm_key_missing`, `gpu_quota_exhausted` and
`gpu_auth_expired` / `gpu_auth_missing` (Colab or Kaggle), `disk_low` (checked before a job starts: under 3 GB free),
`disk_full`.

Job errors (in `job.error` and in `error` events) also use these codes:
- `cancelled`, `llm_key_missing`, `llm_unavailable`, `llm_quota`, `no_internet`, `disk_low`, `disk_full`,
  `ffmpeg_missing`, `no_subtitles`, `folder_denied` (M7d: macOS did not allow opening the video's folder), `<step>_failed`
- GPU: `gpu_auth_expired`, `gpu_auth_missing`, `gpu_quota_exhausted`, `gpu_unavailable` (no GPU of that
  type, or another Colab runtime is still running), `gpu_terms`, `gpu_account`
- Remote run: `gpu_run_lost` (starting again resumes from the saved cache), `gpu_run_failed`,
  `gpu_remote_failed`, `results_missing`
- Setup: `<tool>_cli_missing`, `provider_not_implemented`

## Job states

`queued → preparing → waiting_gpu → dubbing → assembling → evaluating → done`, plus `paused`,
`failed` and `partial`. `partial` means a watchable file exists that is dubbed up to `dub_end`.
The allowed moves are in `engine/src/kodama_engine/core/states.py`. In short:
- Pause from any unfinished state; resume returns to the state the job was paused in.
- Cancel goes to `failed` with error code `cancelled`. `failed → queued` restarts a job.
- `done` and `partial` go back to `queued` only for a re-dub.
- With a remote GPU, `waiting_gpu` covers allocation and setup, and `dubbing` covers the worker.

## Endpoints

### `GET /v1/system`
Hardware scan, installed components and provider status.
```json
{"os": "macOS 15.6.1", "chip": "Apple M2", "ram_gb": 16, "disk_free_gb": 120,
 "gpu": {"kind": "apple", "name": "Apple M2", "vram_gb": null},
 "components": {"ffmpeg": "7.0", "engine": "1.0.0", "local_tts": false, "python": "3.12.13"},
 "providers": {
   "gpu": [{"id": "colab", "status": "ready", "label": "Colab (automatic, your Colab account)",
            "message": "Colab CLI installed (login: `colab sessions` once).",
            "quota": "0.4 of 100 compute units used this month",
            "usage": {"used": 0.4, "unit": "compute units", "per": "month", "limit": 100}}, …],
   "llm": [{"id": "gemini-3.8-flash", "status": "ready", "requests_today": 0, "limit_per_day": 250}, …]},
 "data_root": "/Users/me/anime-dub-poc", "pid": 67291}
```
GPU provider `status`: `ready`, `unavailable` (tool or token missing: see `message`), `not_implemented`.
GPU provider ids: `local` ("This computer", M7d; the old id `local_nvidia` is accepted as an alias), `colab`, `kaggle`,
`manual`. The `local` row has `offered`: `false` when this computer cannot make voices (then hide it; `message` is
the one-line reason), `true` when it can (`ready` once the voice tools are downloaded).
`local_gpu` (M7d): the hardware check and the voice tools of this computer, as `GET /v1/gpu/local`.
`quota` only where the engine can track it (Colab units, Kaggle hours); `manual` has a plain `note` instead
(its GPU time is the user's own notebook session).
`usage` (v1.0.3), with `quota`: what **Kodama itself** used this period (`used`, in `unit` per `per`) and the period's
`limit`, `null` when there is no fixed total (Colab Free). Colab's `limit` follows `colab_plan` in the GPU settings.
The app shows it only once the account is connected.

### `GET /v1/keys` · `PUT /v1/keys`
The app hands its API keys (from the OS keychain) to the engine after every start. The engine keeps
them **in memory only**: never on disk, in a log, a job zip, a command line or a response. Steps it
runs get them through their environment; an app key wins over the same key in `.env` (dev only).
Names: `gemini` (`GEMINI_API_KEY`), `groq` (`GROQ_API_KEY`), `kaggle` (`KAGGLE_API_TOKEN`); M7d also `openai`
(`OPENAI_API_KEY`), `anthropic` (`ANTHROPIC_API_KEY`), `openrouter` (`OPENROUTER_API_KEY`), `custom`
(`CUSTOM_LLM_API_KEY`, optional key of the user's own OpenAI-compatible server).
A string sets a key; `null` or `""` removes the app's value. Keys not in the body stay as they are.
```json
{"gemini": "AIza…", "groq": "gsk_…", "kaggle": null}
```
→ `200` (both methods) — where each key comes from now: `"app"`, `"env"` (`.env` or the engine's
environment) or `null` (missing). Never the values.
```json
{"keys": {"gemini": "app", "groq": "app", "kaggle": null}}
```
Errors: `400 bad_key` (unknown name, not a string, not key-like).

### Language models (M7d): `GET|PUT /v1/llm` · `GET /v1/llm/local`
Which LLM providers write the dub script (and translate, name, judge speakers), in the user's order. The user
needs only one. A provider is asked only when it is `on` and `configured` (a key; `custom`: a URL and a model), in
`order`; Gemini expands to its best → second model and its flash-lite model goes last. Default (no choice made):
`gemini, groq, openrouter, openai, anthropic, custom`. A long 429 (the daily quota) takes a provider out until it
resets (`out_until`, Unix time); short ones are waited out.
```json
{"order": ["gemini", "groq"], "ready": ["gemini"],
 "custom": {"url": "http://127.0.0.1:11434/v1", "model": "qwen3:8b", "name": null},
 "providers": [
  {"id": "gemini", "label": "Google Gemini", "description": "Google's models. A free key …", "site": "aistudio.google.com",
   "key_name": "gemini", "needs_key": true, "has_key": true, "on": true, "configured": true,
   "model": null, "default_model": null, "free": true,
   "limits": {"rpm": 10, "rpd": 250, "tpm": 250000, "tpd": null}, "limits_text": "Free tier: 10 requests a minute, 250 a day, 250,000 tokens a minute.",
   "quality_note": null, "local": false, "requests_today": 12, "out_until": null}, …]}
```
- `id`: `gemini`, `groq`, `openai`, `anthropic`, `openrouter`, `custom` (any OpenAI-compatible server: Ollama,
  LM Studio, …). `key_name`: the name for `PUT /v1/keys`. `needs_key: false` for `custom`.
- `limits`: published free-tier limits (null fields: not published; `limits: null`: paid per use).
- `quality_note`: set for a model on this computer (small local models translate worse).
`PUT /v1/llm` takes any of `{"order": [ids in use, first tried first], "models": {"openai": "gpt-5-mini", "anthropic": null},
"custom": {"url": "http://127.0.0.1:11434/v1", "model": "qwen3:8b"}}` (`null` model = the default) and answers like
`GET`. Errors: `400 bad_option`.
`GET /v1/llm/local` → `{"servers": [{"id": "ollama", "name": "Ollama", "url": "http://127.0.0.1:11434/v1", "models": ["qwen3:8b"]}]}`:
Ollama / LM Studio running on this computer right now (empty list when none).
Dubbing without any ready provider fails with `llm_key_missing` ("No language model is set up").

### Self-check (M7d): `GET /v1/health` · `POST /v1/repair`
What the engine needs on this computer, checked by the app on every start.
```json
{"ok": false, "problems": [
  {"id": "ffprobe", "message": "The video tool ffprobe is missing or does not start.", "action": "Press Repair: …", "repair": "runtime"},
  {"id": "vad_model", "message": "The small speech-detection model (2 MB) is not downloaded.", "action": "…", "repair": "engine", "minor": true}]}
```
- `repair`: `runtime` (the app reinstalls its tools: Python, packages, ffmpeg), `engine` (`POST /v1/repair` fixes
  it), `null` (the user must act, e.g. a read-only disk). `minor`: not a blocker (`ok` stays true); missing models
  are also downloaded by themselves when used.
`POST /v1/repair` `{"items": ["vad_model"]}` → `{"fixed": [...], "failed": [{"id", "message", "action"}], "ok", "problems"}`.

### `POST /v1/jobs`
Create one job per file. `options` are all optional:
- `start` + `duration`: a clip; without them the whole video.
- `gpu`: `manual | colab | kaggle`, default `manual`.
- `gpu_type`: for the estimate and the Colab GPU, `Tesla T4 | NVIDIA L4`.
- `quality`: `fast | high`.
- `gpu_fallback`: other GPU providers to try, in order, when `gpu` cannot run the job at all (no login,
  no quota, no GPU free, tool missing), e.g. `["kaggle", "manual"]`. Only before a remote run starts dubbing;
  each switch sends a `warning` event with code `gpu_fallback` and sets the job's `notice`.
  **Colab busy with this app** is not a reason to fall back (M6b): the job waits (`waiting_gpu`, `notice`
  "Waiting for Colab: another dub is using it") and then runs on the **same Colab session** (setup once). A
  finishing Colab run hands its session to the next waiting Colab job instead of closing it. Waiting Colab jobs run
  first come, first served.
- `kaggle_parallel`: default `true` (Settings → "Use Kaggle in parallel when the queue is long"). While the job waits
  for the shared Colab session and its expected wait is over 30 min, `kaggle` is in `gpu_fallback`, Kaggle is set up
  and no other job of this app is on Kaggle, the job runs on Kaggle at the same time (`notice` "Colab is busy for
  about 45 min, so this one runs on Kaggle at the same time."). Short clips (under 5 min of video) keep waiting
  for Colab.
- `mode`: `dub` (default) or `subtitles` — only the English subtitle track, no voices, no GPU: the MKV keeps
  every original track and gets "English (AI)" (M6b).
- `audio_track`: the ffprobe index of the audio to dub from (default: from `POST /v1/source`'s plan).
- `keep_original`: e.g. `["21:30-23:00"]`.
- `evaluate`: default `true`.
- `sub_track`, `subs`.
- `series`: the series the video belongs to (see Series); default: recognised from the file name.

`"start": true` at the top level starts the jobs at once.
```json
{"files": ["/Users/me/Videos/Lantern_Keeper_03.mkv"],
 "output_dir": "/Users/me/Videos/Dubbed",
 "options": {"start": "13:30", "duration": 80, "gpu": "colab"}}
```
→ `201` `{"jobs": [<job>]}`

### `GET /v1/jobs` · `GET /v1/jobs/{id}`
→ `{"jobs": [<job>, …]}` · `<job>`:
```json
{"id": "j_6ada80", "state": "dubbing", "file": "/Users/me/…/Lantern_Keeper_03.mkv",
 "clip_id": "Lantern_Keeper_03_1330", "gpu_provider": "colab", "running": true,
 "options": {"full": false, "start": "13:30", "duration": 80.0, "gpu_type": "Tesla T4", "evaluate": true,
             "keep_original": [], "tts_quality": "fast"},
 "progress": {"remote": {"provider": "colab", "session": "kodama-j-6ada80", "remote_state": "dubbing",
                         "chunk": 0, "chunks": 1, …}},
 "error": null, "output": null, "output_dir": null, "resume_state": null,
 "created_at": "2026-12-03T15:16:03Z", "updated_at": "2026-12-03T15:23:41Z"}
```
- `running`: the engine is working on the job now (a step or watching its GPU run).
- `waiting`: `true` while the job waits for a GPU on any provider (allocation, a provider's queue, Colab busy with
  another job, setup): show "Waiting", no percent and no bar (M6b).
- `queue`: `null`, or while the job waits for the shared Colab session behind other jobs of this app:
  `{"provider": "colab", "place": 1, "label": "Next on Colab", "wait_s": 1500, "ready_s": 2400}` (`ready_s`: until
  its dub is ready: the wait plus its own GPU, assembling and checking time; the app says "Starts in ~25 min · ready
  in ~40 min"). A Colab job in `waiting_gpu` that holds or is taking the session: `{"provider": "colab", "place": 0,
  "label": "Setting up the GPU", "setup_s": 300}` ("On Colab: setting up the GPU (about 5 min)"). `place` 1 runs next ("Next on
  Colab"), then "2nd in queue", "3rd in queue", …; `wait_s` is the expected wait in seconds or `null`.
- `run_order`: the order the engine works through unfinished jobs (`0` first: the ones running now, then the
  waiting ones by `queue.place`, then the rest by creation); `null` for finished jobs. Show "In progress" in this order.
- `notice`: `null` or `{"message": "Colab was busy, so this runs on Kaggle.", "details": "…the provider's full
  text…"}` — one short line, the long text only behind "Details".
- `move_to`: `"colab"` when the job has waited in the Kaggle queue for more than 15 min and Colab is free:
  offer "Move to Colab" (`POST /v1/jobs/{id}/move {"gpu": "colab"}`); else `null`.
- `source`: what the dub is made from (set after preparing; M6b): `{"mode": "subtitles" | "translated" |
  "transcribed", "language": "ja", "note": "…" | null}` (`transcribed`: the quality may be lower).
- `eta`: overall progress for a progress bar: `{"percent": 42, "eta_s": 610, "stage": "dubbing"}`. `percent` is 0–100
  over all stages (preparing → GPU setup → dubbing → assembling → evaluating, sized from the pre-flight estimate);
  `eta_s` is seconds left, or `null` when it cannot be known (queued, paused, failed, a manual GPU). Re-read the job
  (or the list) every few seconds while it runs; `progress` events carry chunk x/y as before.
- After results: `progress` has `chunk`, `chunks`, `dub_end`, `results_zip`.
- When done: `output` is the MKV. A job is `done` only when that file exists; when assemble cannot produce or
  save it, the job fails with `output_missing` / `output_folder` ("Try again" re-assembles from the GPU results).
- `output_exists` (M7d fixes): `true` / `false` for a `done` or `partial` job with an `output` (the file was moved or
  deleted later: the app offers "Show log" and "Locate file…"), `null` otherwise. On start the engine delivers
  the MKV of a `done` job that has none but whose assembled MKV is still in the engine's `output/`.
- `resume_at` / `resume_reason` (M7d): `null`, or when a job waiting for a quota reset continues by itself (see
  "Waiting for a quota reset").
  M8c adds `resume_reason` values without `resume_at`: `internet` | `disk` | `battery` (a paused job that continues
  by itself when that is back) and `restart` (stopped by a crash / power loss / forced restart; see "Lifecycle").
  M7e adds `llm_best` and `llm_choice` (with `resume_at`: waiting for the best language model; see "M7e part 1").
- `llm_choice` (M7e): `null`, or the choice the user is asked while `resume_reason` is `llm_choice`.
- `activity` (M8c): `null`, or `{"kind": "uploading" | "downloading" | "reusing", "part": 2 | null, "of": 9 | null}` — what the
  job moves right now (also while its GPU works on another part); the app shows "Uploading part 2 of 9".

### `GET /v1/jobs/{id}/events?limit=50`
Catch-up after a reconnect: the job's last events (the same objects as the WebSocket) and its state history.
`{"events": [<event>, …], "history": [{"from_state": "queued", "to_state": "preparing", "ts": …, "note": null}, …]}`

### `GET /v1/jobs/{id}/log` (M7a)
The job's step log, for "Show log": `{"text": "...", "truncated": false}` (the last 200 kB; `""` before any step ran).

### `DELETE /v1/jobs/{id}`
Removes the job from the list (its history and events too). The dubbed video and caches stay (see
`/v1/storage`). → `{"ok": true, "id": "j_6ada80"}`. A job that is working (preparing, assembling,
evaluating, or with a remote GPU run open) → `409 job_busy`: cancel it first.

### `GET /v1/jobs/{id}/thumbnail`
A JPEG frame of the job's video, 320 px wide (`image/jpeg`; made once, kept in `<app-data>/thumbs/`).
`404 not_found` when no frame can be made (the job works without it).

### `POST /v1/jobs/{id}/start|pause|resume|cancel`
- `start` (`202`, body optional: `{"gpu": "colab"}`):
  - queued / waiting_gpu: starts the job.
  - failed: starts it again **from the last finished step of its run** (pauses in between count): from its GPU
    results when it failed while assembling / evaluating, from its prepared job zip when it failed while uploading /
    dubbing, else prepare again, which reuses every cached piece (audio, transcript — saved after every speech chunk
    —, script, speakers); a remote run keeps its finished chunks / parts. While it skips, `activity` is
    `{"kind": "reusing"}` ("Reusing saved work…"), gone at the next state change.
  - paused: resumes it.
  - partial, or dubbing on a remote GPU: continues or re-attaches.
  - Anything else gets `409`.
- `pause`: the job stops at once. A remote GPU run goes on; resume re-attaches to it. Pausing a paused job is a
  no-op (`200`): a move into the state a job is already in never errors, and nothing about pausing, quitting, a crash
  or an engine restart ever marks a job failed (they leave it `paused` with Resume). An unexpected engine error fails
  only a working job, as `internal_error` "Something went wrong in the engine." with the exception in `details`;
  exception names (`InvalidTransition`, `RuntimeError`, …) never appear in `message` / `action`.
- `resume`: back to the paused state, and the engine continues. On a `done` job with `redub_stopped`: the waiting
  fixes are applied and re-dubbed (`202`).
- `cancel`: `failed` with `cancelled`; a Colab GPU is released.
- All return `200` with the job. Invalid moves (e.g. resuming a job that is not paused) get `409`.
- `start`, `resume` and `cancel` clear a waiting `resume_at` (the user decided).

#### Waiting for a quota reset (M7d)
When a language model's or the GPU's quota runs out and no fallback can take the job, it does not fail: it waits
and the engine continues it by itself after the reset (checked every minute).
- Before dubbing: the job is `paused` with `resume_at` (unix time) and `resume_reason` (`llm` | `gpu`) on the job and a
  `notice` ("Google Gemini's daily limit is used up; this continues automatically after 09:00.").
- During dubbing: what is finished is assembled as usual (`partial`, watchable), with `resume_at` when the GPU quota
  ended the run; after the reset it goes on from there (`waiting_gpu`).
- At `resume_at` the engine resumes it and sends a `resumed` event (the app shows a notification).

### Manual GPU (the user runs the notebook) (M8b)
A job with `gpu_provider` `manual` waits in `waiting_gpu` until its results are brought back. Such a job has
`manual`: `{"job_zip": "/Users/me/Library/Application Support/Kodama/data/output/Ep 3_full_job.zip", "exists": true,
"in_drive": false}` (`in_drive`: the job zip was also copied to the Google Drive folder the notebook reads, when
Google Drive for desktop is installed). Other jobs have `"manual": null`.

`POST /v1/notebook` → `{"notebook": "<app-data>/notebook/Kodama GPU worker 1.0.0.ipynb", "version": "1.0.0",
"colab_url": "https://colab.research.google.com/#create=true"}`: a fresh copy of the notebook that belongs to **this
engine** (the one shipped with the running app version), written on every call; older copies in that folder are
deleted, so the user is never handed a stored old notebook. The worker code itself always comes from the job zip.

`POST /v1/jobs/{id}/results` `{"file": "/Users/me/Downloads/Ep 3_full_results.zip"}` → `202` + the job: imports the
results zip the notebook saved, then assembles (and evaluates) like any other job. `400 bad_request` when the file is
missing or not a `.zip`; `400` `results_invalid` / `results_wrong_job` / `results_empty` (plain words) when it is not this job's results (a job zip, another
clip, no finished chunk); `409 invalid_transition` unless the job is `waiting_gpu` / `partial`.

### `POST /v1/jobs/{id}/output` (M7d fixes): "Locate file…"
`{"file": "/Users/me/Movies/Old/Ep 1 [EN dub].mkv"}`: the dubbed video of a `done` / `partial` job was moved; the
job points at the new place. → the job. `400 bad_request` when the file does not exist or is not an `.mkv`;
`409 invalid_transition` for other states.

### `POST /v1/jobs/{id}/move` (M6b)
`{"gpu": "colab"}`: a job waiting for its GPU (not yet dubbing) leaves its provider's queue (the Kaggle run is
cancelled) and runs on that provider instead. → the job. `409 invalid_transition` once it is dubbing; `400
bad_request` for an unknown provider.

### `POST /v1/estimate`: the pre-flight estimate of videos before they are added
For the add-videos list (nothing is created or saved). Body:
`{"videos": [{"file": "/…/Ep 12.mkv", "start": "1:45" | null, "duration": 120 | null, "subtitles_only": false}],
"gpu": "colab" | null}` (`gpu`: where voices are made, the app's "Dub on"; default `colab`).
```json
{"videos": [{"file": "/…/Ep 12.mkv", "video_s": 1420.0, "gpu_minutes": 9.2, "colab_units": 0.3, "llm_requests": 4,
             "summary": "Can dub all 24 min now (…)", "limited_by": null}],
 "total": {"gpu_minutes": 12.1, "colab_units": 0.8, "gpu_hours_left": 55.3, "fits": true, "limited_by": null,
           "text": "About 12 min GPU · 0.8 Colab units · fits today's limit",
           "llm_note": null | "Language models: about 30 requests are needed and 12 are left today; some scripts wait until 09:00.",
           "units_limit": 100, "units_share": 0.008, "large": false, "setup_shared_minutes": 7.8}}
```
GPU setup is counted once for videos that share a session (Colab and this computer run one after another in one
session; Kaggle and Manual set up each run): `setup_shared_minutes` is what that saves against the rows' sum.
`units_limit` / `units_share`: the provider's monthly quota in its own units (Colab compute units) and the share of it the
batch uses (`null` for hour quotas or no quota). `large`: more than 10 units or more than 10 % of the monthly units.
Each video is the same `GET /v1/jobs/{id}/preflight` estimate as a job not prepared yet (the whole video's length from
`POST /v1/source`, or the clip; a clip prepared before counts as prepared). Subtitles-only videos need no GPU
(`gpu_minutes: 0`). `fits`: the whole batch fits the GPU quota left (`gpu_hours_left`, `null` = no limit) and the
language models' requests left today; else `limited_by` `gpu` | `llm`. A file that cannot be read gets
`{"file", "error": {…}}` and does not count. Errors: `400 bad_request` when `videos` is not a list.

### `GET /v1/drafts` · `PUT /v1/drafts`: the add-videos list
The videos added but not dubbed yet, with every choice on their row, kept in the job database so the list survives
switching screens, closing the window and restarting. The app owns `choices` (the engine stores it as given):
```json
{"drafts": [{"file": "/Users/me/Videos/Ep 12.mkv", "exists": true,
             "choices": {"ticked": true, "clip": {"start": "1:45", "end": "3:45"} | null, "subtitles_only": false,
                         "language": "ja" | null, "audio_track": 2 | null, "series": "Tomb Raider King" | null,
                         "dub_anyway": false}}]}
```
`PUT` replaces the whole list (in its order) and answers like `GET`. `exists`: the file is still there (false: moved or
deleted). A row leaves when the app removes it (✕) or dubs it. Errors: `400 bad_request` when `drafts` is not a list of
`{"file": str, "choices": {}}`.

### `POST /v1/source` (M6b): what a video can be dubbed from
On adding a video, before any job (no GPU; the first call per file takes a few seconds: the spoken language of
each audio track is detected from a short sample when its tag is missing or does not match the speech).
Body `{"file": "/Users/me/Videos/Episode 01.mkv"}` →
```json
{"file": "/Users/me/Videos/Episode 01.mkv", "duration_s": 1420.5,
 "audio": [{"index": 1, "language": "ja", "tag": null, "detected": "ja", "title": null, "default": true}],
 "subtitles": [{"index": 3, "language": "en", "tag": "eng", "kind": "text", "codec": "ass", "title": "Full"},
               {"index": 4, "language": null, "tag": null, "kind": "image", "codec": "hdmv_pgs_subtitle", "title": null}],
 "plan": {"mode": "subtitles", "audio_track": 1, "sub_track": 3, "language": "ja",
          "summary": "Japanese audio · English subtitles", "note": null,
          "can_dub": true, "can_subtitle": false, "reason": null}}
```
- `audio[].language`: the spoken language (ISO 639-1) — the detected one when it differs from the tag.
- `subtitles[].kind`: `text` or `image` (PGS, VobSub: cannot be read); `language` from the text, else from the tag.
- `plan.mode` — how the English script is made:
  - `subtitles`: English text subtitles exist (the normal path).
  - `translate`: only other-language text subtitles: translated to English with the LLM, timing kept.
  - `transcribe`: no usable text subtitles (none, image-based or burned in): the speech is transcribed on this Mac
    (mlx-whisper) and translated; speakers come from the series voice library and the voices. `note` says the
    quality may be lower.
  - `english`: the only spoken audio is English: nothing to dub (`can_dub: false`, `reason` says why);
    `can_subtitle` is true when there are no English subtitles yet.
  With an English track next to another language, the dub is made from the other one and the English track is
  kept. `can_subtitle`: the subtitles-only mode can add something (false when English subtitles already exist).
- In `translate` / `transcribe` the made English subtitles become an "English (AI)" subtitle track of the MKV.
- Errors: `400 video_missing`, `400 not_a_video` (no audio track).
- Any language → English for now.

### `GET /v1/jobs/{id}/preflight`
```json
{"job": "j_6ada80", "prepared": true, "video_s": 80.0, "speech_s": 44.2, "lines": 22, "dubbed_lines": 20,
 "gpu": "Tesla T4", "gpu_minutes": 12.9, "gpu_minutes_cached": 10.4, "gpu_hours_left": 55.33,
 "speed_source": "2 complete earlier run(s) on Tesla T4; 1 from older reports (scaled)",
 "llm_requests": 1, "llm_requests_done": 0, "llm_requests_left": 2500, "can_dub_minutes": 1.3,
 "summary": "Can dub all 1 min now (~13 GPU min on Tesla T4; 0.4 of 100 compute units used this month, ~55.3 GPU h left)",
 "notes": ["If the GPU cache of the last run of this clip still exists: ~10 GPU min (0 line(s) regenerate)."],
 "llm_tokens": 2500, "llm_wait_minutes": 0.0, "limited_by": null, "resume_at": null,
 "llm_limits": [{"provider": "gemini", "label": "Google Gemini", "requests_per_day": 250, "requests_left": 238,
                 "tokens_per_day": null, "tokens_left": null, "requests_per_minute": 10, "tokens_per_minute": 250000,
                 "resets_at": 1796371200, "out_until": null}]}
```
M7d: the language models' limits (requests **and** tokens, per day and per minute) count next to the GPU quota.
- `llm_tokens`: estimated tokens the job still needs; `llm_requests_left`: what the user's set-up providers can still
  answer today at that size (tokens used today are estimated from the requests).
- `limited_by`: `gpu` | `llm` | `null`; `resume_at`: when the rest continues automatically (unix time) or `null`.
- `summary` in plain words: "About 15 of 23 min can be dubbed today; the rest continues automatically after 01:00." /
  "Nothing can be dubbed today: Google Gemini's daily limit is used up. It starts automatically after 09:00, or
  sooner with another provider."
- `llm_wait_minutes`: what the first provider's per-minute limits add (also a note when ≥ 1 min).

### `GET /v1/jobs/{id}/media`
What the player needs for a finished (`done`) or `partial` job's video (M5). The app plays `file` itself.
```json
{"job": "j_6ada80", "file": "/Users/me/Movies/Kodama/Lantern_Keeper_03 [EN dub].mkv",
 "duration_s": 81.19, "line_offset_s": 1.192, "partial": false, "dub_end_s": null,
 "chapters": [{"title": "Part 02", "start_s": 0.0, "end_s": 81.192}],
 "audio": [{"index": 0, "language": "eng", "title": "English (AI dub)", "default": true, "dub": true},
           {"index": 1, "language": "jpn", "title": "Japanese", "default": false, "dub": false}],
 "subtitles": [{"index": 0, "language": "eng", "title": "English (AI dub)", "default": true, "dub": true},
               {"index": 1, "language": "eng", "title": "English", "default": false, "dub": false}]}
```
- `line_offset_s`: add it to a line's `start`/`end` (from `/lines`) to get the time in this video.
- `dub_end_s`: in a partial dub, the video time where the dubbed part ends (`null` when all is dubbed).
- `audio` / `subtitles`: in file order; `index` counts within the kind (the n-th audio track).
- `404 no_output` while there is no video yet.

### `GET /v1/jobs/{id}/lines` · `PATCH /v1/jobs/{id}/lines`
After a GPU run these are the dubbed lines with flags; before it, the prepared script.
`flags` from the GPU run: `too_long`, `too_short`, `wrong_voice?`, `weak_voice_match`. From the evaluator
(after `evaluating`): `timing` (starts/ends off the Japanese voice), `wrong_words` (what was heard differs from
`dub_text`), `japanese_left`, `voice_mismatch`, `inconsistent_voice` (differs from the character's other lines),
`loudness`, `weak_delivery` (the judge's emotion/naturalness score is low), `no_voice`.
Each problem has a severity: `flags` holds only the **strong** ones (show them by default), `hints` the minor ones
(behind "Show minor hints"). Strong: `no_voice`, `japanese_left`; `wrong_words` with ≥ 40 % of the words wrong;
`timing` off by more than 0.6 s; `too_long`/`too_short` by ≥ 30 %; `weak_delivery` with a judge score ≤ 2;
`voice_mismatch`/`inconsistent_voice`/`weak_voice_match` only when clearly below **that character's own baseline**
(under 0.6 × the character's median in this clip and under 0.35). Everything else (including `wrong_voice?` and
`loudness`) is a hint. A code is in at most one of the two lists. `warnings` are the worker's
own words; `heard` is what speech recognition heard in the dub (`null` without an evaluation).
`characters` are the job's characters (for "change character"); `series` the series the job belongs to.
`speakers` says where the speaker names come from: `source` is `subtitles` (the subtitle file names each line's
speaker, e.g. the ASS "Name" field), `subtitles + language model`, `language model` (guessed from the dialogue;
`model` names it) or `none` (nothing answered). `warning` (`{"message", "action"}`, like an error) is set whenever
the speakers could not really be identified (a quarter or more of the lines without a speaker, nothing answered, or
one speaker given most lines of a scene by a guess); the app shows it, never hides it.
Since the Watch & review redesign the warning is in plain words and also carries `details` (the technical words:
which model, why it failed; the app shows them behind "Details"). When the reason is Gemini's free daily quota it
also has `"code": "llm_quota"` and `retry_at` (unix time of the reset, midnight Pacific; the app shows it in local
time): after that time the engine prepares the finished job again by itself on the Mac (no GPU, once per job; only
the speaker names are asked again, everything else is cached). Lines whose speaker changed then come back
`"pending": true` with the new `character` (see PATCH below), and `speakers.named_again` =
`{"at": <unix time>, "changed": [line ids]}` says so (otherwise `null`); the app offers to re-dub only those
lines, with the usual `/redub/estimate`. A `warning` event with code `speakers_named` is sent when it is done.
`voices` lists each character's voice reference from the GPU run: `reference` = the original lines it was cut from
(clean lines only: little music/noise left after separation, at least 3 s, each line's audio confirmed as that
character and not another one), or `null` with a `warning` (its lines then use their own clip as the voice).
`reference.source` is `clip` (made from this clip) or `library` (from the series' voice library, M6).
`[]` before the first GPU run.
```json
{"job": "j_6ada80", "dubbed": true, "evaluated": true,
 "series": {"id": "s_the-lantern-keeper", "name": "The Lantern Keeper"},
 "characters": ["Reyes", "Tobin", "Mira"],
 "speakers": {"source": "language model", "model": "gemini-2.5-flash", "unknown": 0, "from_subtitles": 0,
              "warning": null, "named_again": null},
 "voices": [{"character": "Reyes", "lines": 9, "reference": {"lines": [3, 12], "seconds": 7.4, "snr_db": 19.2, "source": "clip"},
             "warning": null},
            {"character": "Mira", "lines": 2, "reference": null,
             "warning": "no good voice reference: only 1.6 s of speech; its lines keep their own clip as the voice"}],
 "lines": [
  {"id": 22, "start": 74.654, "end": 75.759, "sub_text": "Ryuhei Sawamura?", "dub_text": "Sawamura…?",
   "character": "Mira", "emotion": "thoughtful", "skip": false, "flags": ["too_long"], "hints": ["weak_voice_match"],
   "warnings": ["needs rewrite: too long (2.51s vs 0.90s even at 1.10x)"], "heard": "Sawamura?"}]}
```
- v1.0.5 voices and names. Each line also has `label` (the name to show: the character when the speaker is known
  from the subtitles, the user or a sure guess; otherwise `"Voice N"`, N per voice group of the GPU run, in order of
  first appearance; `null` for a kept-original line without a name), `voice_ref` (where its voice came from:
  `own` = its own separated original voice, `nearby` = with nearby lines that sound like it, `character` = a saved voice
  of this clip that sounds like it, `chosen` = the voice the user picked with `voice_bank`; `null` before the GPU run)
  and `revoice` (bool: dubbed before v1.0.5 with a voice chosen by its speaker name). A name is a label: the GPU never
  picks a voice by name, so a PATCH that changes only `character` is not `pending` (nothing to re-dub).
  `GET /v1/jobs/{id}/revoice` → `{"count", "line_ids", "estimate"}` (the `revoice` lines and the re-dub estimate as
  `GET …/redub`; `count: 0`, `estimate: null` when there is nothing). `POST /v1/jobs/{id}/revoice` → 202 + the job:
  a re-dub of those lines with the script kept (`progress.revoice`); the GPU regenerates only lines whose voice
  reference changes. 409 `job_busy` / `nothing_to_revoice`.
- PATCH body: only the changed fields. Changeable: `dub_text`, `character`, `emotion`, `skip`
  (`skip: true` = keep the original voice for this line), and the take fixes (M5b):
  `new_take` (true: a new random take, i.e. a new seed), `stronger_emotion` (true: a wider emotion reference, more of
  the original delivery), `emotion_from` (the id of another line of the same character whose original clip becomes
  the emotion reference; `null` = the line's own clip), `more_room` (true: the line may run on up to 1.5 s into the
  free time after it, never into the next line's voice). `false`/`null` removes a take fix.
  `{"lines": [{"id": 22, "dub_text": "Sawamura?", "emotion": "surprised"}, {"id": 7, "new_take": true, "stronger_emotion": true}]}`
  A line with take fixes carries them in GET as `"take": {"new_take": true, "stronger_emotion": true, "emotion_from": null, "more_room": false}`.
  Only lines with a take fix get a new cache key on the GPU; every other line stays cached.
- Each line has `versions` (how many earlier versions are kept, see below).
- The response is the lines as they are now. Changed lines carry `"pending": true` until the next re-dub
  (also lines whose name pronunciation changed, see `/names`, and lines whose speaker changed because the clip
  was prepared again after the GPU run, e.g. speakers identified anew: `character` is then the new one).
- Fixes are saved in the clip's `work/clips/<clip>/overrides.json` (rules with `"by": "app"`; they win
  over hand-written rules), so the CLI and the app share them.

### Quick fixes (M5b): `GET /v1/jobs/{id}/lines/{line}/voices` · `POST /v1/jobs/{id}/lines/{line}/adapt` · `POST /v1/jobs/{id}/describe`
The player's timeline menu (Wrong voice / Wrong words / Too fast / Cut off / Wrong emotion / Keep original) turns
into ordinary line fixes (`PATCH /lines` fields above), collected by the app and applied in one re-dub. A range on
the timeline selects every line it touches (the app does that from `/lines` and `line_offset_s`). Three helpers:

- **voices** — which characters the line's original (Japanese) voice sounds like, best first, compared with each
  character's voice bank (speaker embeddings on this Mac, no GPU). `[]` before the first GPU run.
  `{"line": 7, "matches": [{"character": "Tobin", "score": 0.71}, {"character": "Reyes", "score": 0.32}]}` (at most 3)
- **adapt** — a new English line from the LLM (Gemini → Groq fallback), **not saved**: the app shows it in the
  editable text. Body `{"mode": "subtitle"}` (re-adapt from the subtitle) or `{"mode": "shorter"}` (a shorter line
  that fits the Japanese timing). → `{"line": 7, "dub_text": "Sounds tasty.", "target_s": 1.2, "words": "1-3 words",
  "provider": "gemini-2.5-flash"}`. Errors: `503 llm_unavailable` (no provider answered; message + what to do).
- **describe** — the user's own words → proposed fixes, **never saved or applied**: the app lists them for
  confirmation. Body `{"text": "Tobin sounds bored at 12:40, and Okabe's name is wrong", "at_s": 760.2}` (`at_s`:
  the player position, optional; times in the text are video times). →
  ```json
  {"fixes": [{"line": 31, "kind": "wrong_emotion", "change": {"new_take": true, "stronger_emotion": true,
              "emotion": "excited"}, "why": "Tobin at 12:40 should sound fired up, not bored."}],
   "names": [{"name": "Okabe", "say": "Oh-kah-beh", "lines": [33, 40], "why": "The name was read wrong."}],
   "note": "", "provider": "gemini-2.5-flash"}
  ```
  `kind` is one of `wrong_voice`, `wrong_words`, `too_fast`, `cut_off`, `wrong_emotion`, `keep_original`; `change`
  is the PATCH fields the fix would set (for `too_fast` the shorter text is already in `dub_text`). `names` are
  name-spelling changes (`PATCH /names`). `note` explains anything that could not be turned into a fix.
  Errors: `400 bad_request` (empty / over 1000 chars), `503 llm_unavailable`.

### Line versions: `GET /v1/jobs/{id}/lines/{line}/versions` · `GET …/versions/{n}/audio` · `POST …/versions/{n}/revert`
Before a re-dub changes a line, the engine keeps the line as it was: its text, character, emotion, keep-original,
take fixes, and its generated voice (`audio`). Oldest first; the current line is not in the list.
```json
{"line": 7, "versions": [{"version": 1, "at": 1764850000.5, "dub_text": "S-Sounds tasty.", "character": "Tobin",
  "emotion": "nervous", "skip": false, "take": null, "audio": true}]}
```
- `…/audio`: that version's voice alone (`audio/wav`; `404` when it was not kept).
- `…/revert`: makes that version's settings the line's pending fix (as a PATCH would) → the lines (like PATCH).
  The next "Apply fixes" re-dubs it with those settings; a version made with a fixed seed (`new_take`) comes back
  as the same take, an older one is generated again with the same text, voice and emotion.
- Errors: `404 version_not_found`.

### `GET /v1/jobs/{id}/names` · `PATCH /v1/jobs/{id}/names`
How the names in this job are pronounced: one spelling for the voice model per name, for the whole series
(`glossary/<series>.json`). `say` is what the voice model reads; `set_by`: `auto` (checked by speech
recognition on the GPU) or `you`.
```json
{"series": {"id": "s_the-lantern-keeper", "name": "The Lantern Keeper"},
 "names": [{"name": "Saeki", "say": "Saehki", "set_by": "auto", "lines": [4, 7]}]}
```
PATCH `{"names": [{"name": "Saeki", "say": "Sah-eh-kee"}]}`: the spelling is used from the next re-dub on, for every
episode of the series, and automatic checks no longer change it. `"say": null` gives the name back to the
automatic checks. → the same as GET. Errors: `400 bad_name` (not a name of this job, or `say` empty / over 60 chars).

### `GET /v1/jobs/{id}/redub?line_ids=22,23` · `POST /v1/jobs/{id}/redub`
GET: what a re-dub of these lines would take, before starting it (all of it is one GPU run):
```json
{"job": "j_6ada80", "lines": 2, "gpu_provider": "colab", "gpu": "Tesla T4",
 "setup_s": 397, "gpu_s": 210, "mac_s": 87, "total_s": 694, "calibrated_from": 4,
 "stages": {"preparing": 4, "waiting_gpu": 397, "dubbing": 210, "assembling": 3, "evaluating": 80},
 "summary": "About 12 min: GPU setup ~7 min, 2 lines ~4 min, finishing on this Mac ~1 min."}
```
Calibrated from real runs on the job's GPU provider (`calibrated_from` = how many; 0 = the pre-flight's speeds):
every finished run keeps its wall-clock seconds per state, the GPU, and each regenerated line's generation
seconds in `<app-data>/timings.json` (older runs are read from the job history). `stages` is the plan the
running re-dub's `job.eta` counts with, so the time left starts at `total_s` and only counts down.
POST body (optional): `{"line_ids": [22]}`. For a job that is `done`, `partial` or `failed`: → `queued` → the
full pipeline with the saved fixes and name spellings, in one GPU run. Prepare applies them, and the GPU
regenerates only lines whose text, voice or keep-original changed; the rest come from the cache (Colab keeps a
copy of each job's cache). The new video replaces the old one at the same path when it is ready (the old file
is not changed in place, so a player that has it open keeps working). `job.eta` counts with the re-dub estimate's `stages`.
→ `202` with the job. While the job is running → `409 job_busy`.
**Applying fixes never writes other lines again**: the re-dub's prepare keeps every line's dub script, speaker and
run-on room from the last prepare (the language model writes only a line that has no script yet, e.g. a changed
subtitle), so lines without a fix keep their exact text and cached audio, and a busy best model cannot stop it. A fix
re-dub has `progress.fixes` (Improve and style re-dubs write their lines again on purpose). While any re-dub runs, `output` is
`null` but `GET …/media` and the player keep the last video (`progress.previous_output`), so Watch & review stays open.
`{"line_ids": [...], "when": "after"}` while a re-dub of fixes runs: **the next batch** ("Apply when this finishes").
The saved fixes and name spellings (review work, still editable) are applied by the engine when the running re-dub
finishes, and that re-dub starts by itself (saved in the job database, so it survives a restart; a re-dub that fails
or is cancelled leaves them saved for the user's own Apply). `409 nothing_running` when no fix re-dub runs.
Jobs have `redub_fixes` (how many fixes the running fix re-dub applies, else `null`) and `fixes_queued` (the next
batch waits for it).
**A fix re-dub that fails or is cancelled never hides the finished dub**: the job goes back to `done` with its last
video (`output`), its fixes wait again (merged with newer ones; `fixes_waiting`), and the job has `redub_stopped`
`{"fixes": 6, "line_ids": [...], "cancelled": bool, "error": {…}?}` (else `null`) — the app shows "Re-dub of 6 fixes
stopped · Resume"; `resume` re-dubs them. A pause / quit during it leaves it `paused` (Watch & review stays).

### GPU settings (M6c): `GET|PUT /v1/gpu/settings` · `POST /v1/gpu/warmup`
Optional ways to skip the Colab setup wait. Both are **off by default**: an idle GPU still uses Colab units.
```json
{"keep_after_min": 0, "warmup_on_fix": false, "colab_plan": "pro", "idle_units_per_10min": 0.3}
```
- `keep_after_min`: `0` or `10`. After a Colab job or re-dub, keep its session (set up) for this long; the next
  Colab job or re-dub within that time starts at once. Closed by itself afterwards.
- `warmup_on_fix`: the app calls `POST /v1/gpu/warmup` when the first fix of a review is added.
- `idle_units_per_10min`: what 10 idle minutes cost on Colab (from `limits.json`); read-only.
- `colab_plan` (v1.0.3): `"free"`, `"pro"` (100 compute units a month), `"pro_plus"` (500), or `null` (not chosen
  yet: `limits.json`'s value). Sets Colab's monthly `limit` in `usage`, the pre-flight and the quota waits; Free has
  none.
`PUT` takes any of `keep_after_min`, `warmup_on_fix`, `colab_plan` and answers like `GET`. Errors: `400 bad_option`.

#### Speed up GPU setup (M7c): `env_cache` in `GET|PUT /v1/gpu/settings` · `POST /v1/gpu/cache/{provider}/delete`
An opt-in copy of the ready GPU environment (IndexTTS2 + the separation and Whisper packages; no model weights) that
later runs unpack instead of installing it. The first run after turning it on takes as long as before and stores the
copy afterwards. **Off by default.** Kaggle only for now; Colab is `"available": false` (keeping the copy on Google
Drive needs Kodama's own Google sign-in, planned for v2). `GET /v1/gpu/settings` also returns:
```json
{"env_cache": {
  "kaggle": {"available": true, "on": false, "status": "off", "bytes": null, "saved_at": null, "message": null},
  "colab":  {"available": false, "on": false, "status": "unavailable", "bytes": null, "saved_at": null,
             "message": "Not available yet: keeping a copy on Google Drive needs Kodama's own Google sign-in (planned for version 2)."}}}
```
- `status`: `off` | `on` | `deleting` | `unavailable`. `message`: a plain note, e.g. why the last run could not store
  the copy, or why a provider is not available.
- `bytes`: the size of the stored copy (Kaggle: the output of one of your private Kaggle notebooks, the run that
  stored it), `null` before the first run stored it. `saved_at`: ISO time of that run.
`PUT /v1/gpu/settings` `{"env_cache": {"kaggle": true}}` turns it on (`false`: off; the stored copy is kept until
Delete). Colab `true` → `400 not_available`.
`POST /v1/gpu/cache/{provider}/delete` → `202`: turns it off and deletes the private notebook that holds the copy
(status `deleting`, then `off`). Errors: `400 bad_option`, `400 not_available`, `404 not_found`, `409 busy`.

`POST /v1/gpu/warmup` `{"gpu": "colab"}` → `202 {"status": "warming" | "ready" | "busy" | "unavailable"}`: starts a
Colab session and runs only its setup (no job); it is kept like `keep_after_min` (at least 10 min) and taken by the
next Colab job or re-dub. `busy`: a job of this app already holds Colab; `ready`: a set-up session is waiting.

### `GET /v1/storage` · `POST /v1/storage/cleanup`
Disk space the engine uses. Only items with `can_clean` can be cleaned; nothing of an unfinished job is touched,
and dubbed videos, the dub cache (line fixes, cached voices), glossary and settings are never deleted.
```json
{"items": [{"id": "gpu_downloads", "label": "GPU downloads", "bytes": 76546048, "can_clean": true,
            "note": "Results and caches downloaded from the GPU for finished jobs. Re-dubbing those jobs will take longer."},
           {"id": "job_packages", …}, {"id": "logs", …}, {"id": "thumbnails", …},
           {"id": "dub_cache", "bytes": 807403520, "can_clean": false, …},
           {"id": "dubbed_videos", "bytes": 2034237440, "can_clean": false, …}],
 "total_bytes": 3049039872, "data_root": "/Users/me/anime-dub-poc"}
```
Cleanup body: `{"items": ["gpu_downloads", "job_packages", "logs", "thumbnails"]}` (any of them)
→ `{"freed_bytes": 76546048, "storage": <the usage as above>}`.

### This computer as a GPU (M7d): `GET /v1/gpu/local` · `POST /v1/gpu/local/install` · `DELETE /v1/gpu/local`
Offered only when the hardware check passes: Windows / Linux with an NVIDIA card of 8 GB or more (CUDA), or Apple
silicon with 16 GB or more memory (MPS, experimental and slow). Never chosen by itself: the app puts it in the
user's GPU order only when the user picks it.
```json
{"ok": false, "kind": null, "experimental": false, "name": null, "memory_gb": 8, "speed": null,
 "reason": "This Mac has 8 GB of memory; making voices on a Mac needs Apple silicon with 16 GB or more, so a cloud GPU in your own account does it.",
 "state": "not_installed", "step": null, "steps_done": 0, "steps": 5, "error": null, "download_gb": 11.3,
 "items": [{"id": "python", "label": "Python with PyTorch for Apple silicon", "gb": 1.2}, …], "path": null}
```
- `ok` / `kind` (`cuda` | `mps`) / `reason`: the check, in one plain sentence when it fails. `speed`: a plain note.
- `state`: `not_installed` | `installing` (`step` = what is downloading, `steps_done` of `steps`) | `ready` | `failed`
  (`error`: plain words; Download again keeps finished parts). Poll every 2 s while `installing`.
- `items` / `download_gb`: what will be downloaded, for the app's explainer **before** asking (docs/PERMISSIONS.md).
- `POST …/install`: only after the user agreed. `202` + the status. `409 local_gpu_unavailable` when the check fails
  or the disk is too full (message says how much is needed).
- `DELETE`: removes the voice tools → `{"removed": true, …status}`; `409 local_gpu_busy` while downloading.

### `POST /v1/providers/{id}/test`
Does a provider work right now? `id`: `gemini`, `groq`, `openai`, `anthropic`, `openrouter` (a free call with the
key), `custom` (does the server answer and have the chosen model; codes `not_set_up`, `model_missing`), `colab` (is the Colab
login valid), `kaggle` (is the token accepted), `manual`, `local` (hardware check + voice tools downloaded; `local_nvidia` is an alias). Always `200`:
```json
{"id": "gemini", "ok": true, "message": "Gemini accepted the key.", "action": null, "source": "app"}
{"id": "colab", "ok": false, "code": "gpu_auth_expired", "message": "The Colab login has expired (or was never done).", "action": "Sign in to Colab (button above)."}
```
`source` (keys only): where the key comes from, as in `/v1/keys`. Codes: `key_missing`, `key_rejected`,
`unreachable`, `<tool>_cli_missing`, the GPU codes above.

### `GET|POST|DELETE /v1/providers/colab/signin`
The Google login of the Colab tool. The code and tokens are never logged or returned.
- `GET` → `{"state": "signed_in", "account": "me@gmail.com"}` (`account` may be `null` when Google cannot be
  asked right now), `{"state": "signed_out"}`, or `{"state": "needs_code", "url": …}` while a sign-in waits for its code.
- Sign in, in two steps:
  1. `POST {}` → `{"state": "signed_in", "account": …}` (already), or `{"state": "needs_code", "url": "https://accounts.google.com/…"}`:
     open the URL; the user signs in and Google shows a code.
  2. `POST {"code": "4/0A…"}` → `{"state": "signed_in", "account": …}` or `{"state": "failed", "message": "…", "action": "…"}`.
- `DELETE` → `{"state": "signed_out"}`: removes this Mac's Colab login (the token in the macOS Keychain). Running
  Colab jobs are not stopped; the next Colab job needs a new sign-in.

### Series (M6): `GET /v1/series` · `POST /v1/series/guess` · `PATCH|DELETE /v1/series/{id}`
A series is one show across all its seasons ("The Lantern Keeper", "… Harbor Nights", "… S03E02" files are
all `s_the-lantern-keeper`). It owns the name pronunciations (`glossary/<series>.json`, kept in git) and the **voice
library** (below, on this Mac only). A file is matched to a series by its name: the series name the file name
starts with, or a remembered alias (every confirmed file name is remembered); only `guess` also asks the LLM.
```json
{"series": [{"id": "s_the-lantern-keeper", "name": "The Lantern Keeper", "aliases": ["The Lantern Keeper Harbor Nights"],
  "names": 37, "characters": 12, "size_bytes": 2400000, "last_used": "2026-12-04T15:16:07Z",
  "keep": false, "expires_at": "2027-01-15T15:16:07Z"}]}
```
- **guess** — which series a video belongs to, for the confirm/change control when adding it. Body
  `{"file": "/Users/me/Videos/Lantern_Keeper_Harbor_Nights_02.mkv"}` →
  `{"series": {"id": "s_the-lantern-keeper", "name": "The Lantern Keeper"}, "source": "known", "new": false,
  "from_file": "The Lantern Keeper Harbor Nights", "known": [{"id": "s_the-lantern-keeper", "name": "The Lantern Keeper"}]}`.
  `source`: `known` (the file name matches a series or alias), `language model` (the LLM said it is a season of a
  known series, or named a new one), `file name` (a new series named after the file; also when no LLM answers).
- Job option **`series`** (`POST /v1/jobs`): the series name the user confirmed or typed. A known name joins that
  series (the file's own series name becomes an alias); a new name starts a new series. Without it the series is
  recognised from the file name (no LLM).
- **PATCH** `{"keep": true}` keeps the voice library forever (no automatic cleanup); `false` gives it back to the
  cleanup. → the series.
- **DELETE** deletes the series' voice library (the name pronunciations stay) → `{"deleted_bytes": 2400000}`.
- **Automatic cleanup**: a voice library whose series was not used by any job for 6 weeks is deleted, unless
  `keep`. `expires_at` says when (`null` with `keep` or without a library). "Used" = a job of the series prepared or
  dubbed. The engine checks when it starts and every 6 hours.
- Errors: `404 series_not_found`.

### Voice library (M6): `GET|PATCH /v1/series/{id}/voices` · `…/voices/{character}/sample` · `…/clips/{clip}/audio` · `GET|PATCH /v1/series/{id}/names`
Per series, each character's best clean original lines (short mono clips + a speaker embedding each, not whole
stems), collected **after every dub** (and built once from the jobs that existed before M6). Clips follow the
voice-reference rules (`voices` of `/lines`): little music/noise left in the separated voice, the audio confirmed
as that character and not another one; at most 40 s per character (the best are kept).
- A character's **reference** is chosen from all its clips, across episodes (6–10 s, the best first; at least 3 s,
  else `null` and a `warning`). `auto: true` unless the user picked the clips.
- **New dubs use it**: the job takes the series' references along; on the GPU a character whose own clean speech in
  the clip is short (under 4 s) gets the library reference, and a voice group no subtitle or LLM named is named
  after the library character it clearly sounds like. `/lines` `voices[].reference.source` says `clip` or `library`.
```json
{"series": {"id": "s_the-lantern-keeper", "name": "The Lantern Keeper"},
 "characters": [{"name": "Jun", "aliases": [], "clips": 9, "episodes": 2, "seconds": 18.4,
   "reference": {"clips": ["c_3f2a91", "c_08b1c4"], "seconds": 6.2, "quality": "good", "auto": true},
   "warning": null,
   "candidates": [{"id": "c_3f2a91", "seconds": 3.1, "text": "Who did it?", "episode": "Lantern_Keeper_03_full",
                   "score": 0.92, "in_reference": true, "full_rate": false}]}]}
```
  `quality`: `good` (≥ 6 s), `usable` (3–6 s), `none` (no reference: `warning` says why). `candidates`: the
  character's clips, best first (at most 12). `full_rate: false` = cut from the 16 kHz voice the Mac keeps (jobs
  before M6); newer dubs bring full-quality clips.
- **PATCH** one change per request → the voices (like GET):
  `{"rename": {"from": "Announcer", "to": "Commentator", "create": false}}` (the old name becomes an alias, so later
  dubs that say "Announcer" use the same voice, and `/lines` of every episode of the series shows the new name; nothing
  is re-dubbed. `create: true`: a character of the episode with no saved voice yet gets an entry holding the alias
  instead of `404`; the app's Fix → Wrong voice → "Rename character" sends it), `{"merge": {"from": "Tobin (young)", "into": "Tobin"}}` (clips and aliases move),
  `{"reference": {"character": "Jun", "clips": ["c_3f2a91"]}}` (`"clips": null` = automatic again).
  Errors: `404 character_not_found`, `404 clip_not_found`, `400 bad_request`.
- **sample**: the character's reference as heard by the voice model (`audio/wav`, up to 10 s; `404` without one).
  **clips/{clip}/audio**: one clip (`audio/wav`).
- **names**: the series' name pronunciations, as `GET /v1/jobs/{id}/names` but every name of the series (no
  `lines`); PATCH the same body. Errors as there.

### M8b additions (small fixes from testing)

- **Errors** may carry `details`: the technical words (no keys, folders or job ids), for the app's "Details" only.
  `message` / `action` never hold URLs, paths or command-line flags. New codes: `gpu_upload_failed` ("The upload to
  Colab did not finish." / "Press Try again: the parts already uploaded are kept."), `other_dub` (`POST …/output`
  with a file tagged with another job).
- **`POST /v1/source`** body also takes `audio_track` (stream index), `language` (two letters: the user's
  correction) and `force` (true: "Dub anyway"); with any of them the plan is made again (no new detection).
  The answer adds `kodama_job` (null, or `{id, known, state, cache, title, is_output}`: the file is a Kodama dub,
  tagged with the hidden MKV tag `KODAMA_JOB`; `cache` false → prepare again before Fix), `audio[]` entries add
  `votes` (language → count over several speech samples), `sure`, `note` ("The track is labelled English, but the
  speech is Thai.") and `number` (track N as users count them); `plan` adds `other_audio` (["Korean (track 2)"]),
  `sure` (false: "Japanese audio (probably)", never blocks), `track_note`, `can_force` (Kodama decided English: offer "Dub anyway").
  `plan.mode` is `english` only when the speech is clearly English and `force` is not set.
- **Job options** add `source_language` (two letters; the user's choice wins over detection) and `dub_anyway`.
- **Job** adds `output_state`: `ok` | `deleted` (in the Trash, or gone) | `missing` (cannot be found:
  "Locate file…"); `null` when there is nothing to check. Windows: the engine follows a moved file by its file ID
  by itself; macOS: the app keeps a bookmark and posts the new path to `POST /v1/jobs/{id}/output` (a path in the
  Trash makes the job `deleted`).
- **`POST /v1/jobs/{id}/prepare`** → 202 + the job: a done/partial job whose dub cache was cleared is prepared
  again on this computer (no GPU), so Watch & review and Fix work again. 409 for other states.
- **`/lines`** rows add `failed` (the GPU could not dub the line after a retry; it keeps the original audio) with
  the flag `not_dubbed` and the warning "Couldn't dub this line, so it keeps the original audio."
- **Pre-flight** adds `parts` (a long video runs as parts of 10–25 min / ~60 MB, in order, each finished part
  kept; remote names are `<job id>_pNN`) and `colab_units`; the summary says "in N parts" and "about X Colab units".
- **States**: Try again on a job that failed while uploading or dubbing goes FAILED → WAITING_GPU (no prepare).
- **Start / Try again** of a job whose video is no longer there → 400 `video_missing` ("The video of this job is no
  longer where it was added from." / "Put the video back where it was (or add it again), then press Start."); the
  runner fails such a job before any work and before any GPU run (a queued or prepared job found by the engine
  itself, too). `results_missing` reads "The GPU results of this job are no longer on this computer." / "Press Try
  again: …".
- `DELETE /v1/jobs/{id}` never deletes the dubbed video (the app's tooltip: "Remove from Library (the file stays)").

### Lifecycle (M8c): `GET|PUT /v1/lifecycle` · `POST /v1/jobs/pause-all`
No lost work, smart pause / resume. The engine checks every 10 s:
- **Keep awake**: while a job is preparing, waiting for / using its GPU, assembling or evaluating, idle system sleep
  is prevented (macOS `caffeinate -i`, Windows `SetThreadExecutionState`); closing the lid or choosing Sleep still
  sleeps. **After wake** remote runs are followed again (results collected, the next part goes on).
- **No internet**: a network step that fails while offline (prepare's language models, uploads, downloads, a new
  GPU run) pauses the job with `resume_reason: "internet"` and `notice.message` "Waiting for internet…" — no GPU
  fallback is tried, nothing is released; local steps (assemble, evaluate) go on. A remote run being followed is
  never counted as lost while offline (`notice` "Waiting for internet… (the GPU keeps working)", job stays
  `dubbing`; `warning` event `wait_internet`). When the internet is back the job continues (`resumed` event,
  `reason: "internet"` — also for the followed remote run, whose state did not change, so the app drops its warning).
  The app also drops a wait warning (`wait_*`, `quota_wait`, `llm_choice`, `llm_best`, `interrupted`) as soon as the
  job is neither paused nor has a `resume_reason` and its `notice` no longer says it.
- **Disk**: below 2 GB free (work or output folder) a working job pauses (`disk`; a job that would start below 3 GB
  too) and continues only with a 2 GB margin, at 4 GB free (no pausing / resuming back and forth around the limit).
  While paused the job has `disk_need_gb` (whole GB, updated as space frees up) and `notice.message` "Paused: needs
  about 3 GB more free space."; the app adds "Free up space…" (Storage). It continues by itself with no notice.
- **Every wait's words end with the wait**: when a job leaves `paused` (or `partial`) that had a `resume_reason`, the
  engine drops `resume_reason`, `resume_at`, `notice`, `llm_choice` and `disk_need_gb` in the same state change, and
  the app drops any `warning` text it holds for the job on every state / `resume_reason` change. `resumed` events
  with `reason` `disk` / `internet` / `battery` / `restart` are not notified.
- **Battery** (setting `battery_pause`, off): below 20 % and not charging, local work pauses (`battery`; a GPU run
  elsewhere goes on) and continues when charging or above 25 %.
- **On start**: jobs stopped by a crash / power loss / forced restart (or an engine stopped while they worked) get
  `resume_reason: "restart"` + `notice`; with `resume_on_start` (default on) they continue at once (`resumed`,
  `reason: "restart"`), otherwise they stay paused ("Paused · Resume"). Jobs the user paused stay paused.
  **Orphaned remote runs**: a finished run of a paused job is collected (its part is kept, Resume does not redo
  it) and stopped; a run of a failed / done / removed job, and a Colab session `kodama-…` that no job follows, is
  stopped; a still running run of a paused job is left going (Resume re-attaches). Kaggle runs end by themselves.

`GET /v1/lifecycle` → `{"settings": {"resume_on_start": true, "battery_pause": false}, "keep_awake": bool, "online":
bool, "battery": {"percent": 80, "charging": true} | null, "disk_free_gb": 120.5 | null}`. `PUT` takes any of the
settings (booleans; else 400 `bad_option`) and answers like `GET`.

`POST /v1/jobs/pause-all` → `{"paused": [ids]}`: every working job pauses (a remote GPU run goes on and is
re-attached on Resume) and jobs waiting to continue by themselves (quota, internet, disk, battery) stop waiting —
nothing continues until the user resumes. Used by the app's tray "Pause all" and "Pause and quit".

**Long videos** (Colab, parts on one session): while part N dubs, part N+1's package is sent to the runtime
(`/content/next/`) and taken there by part N+1's start without sending it again; a finished part's results (and
cache) are moved aside on the runtime (`/content/done/`) and downloaded while the next part dubs, then kept. The
session is stopped only after every download. `activity` shows each transfer.

### M7e part 1: model quality, translation style, "What happened?"

**Grades and the fallback setting.** `GET /v1/llm` gives each provider `grade` (`"best"` · `"good"` · `"basic"`, for
writing the dub script, from our tests or the model's class) and `grade_tested` (bool), plus top-level `fallback`:
`"ask"` (default) · `"wait"` · `"continue"` — "When the best model isn't available", and `ask_timeout_min` (`1` · `5`
(default) · `15`, v1.0.4: how long "ask" waits for an answer). `PUT /v1/llm {"fallback": …, "ask_timeout_min": …}`
changes them (400 `bad_option` otherwise).

Only **quality steps** (the dub script and its word-range fixes, translated subtitles) follow that setting; speaker
naming, the name list, checks and explanations take any model in the user's order. When a quality step finds only
models of a lower grade than the best one set up:
- `continue`: the next model writes it (its lines are tagged, below);
- `wait`: the job is paused with `resume_reason: "llm_best"` and `resume_at` (when the best model is back: its quota
  reset, else 15 min); it continues by itself (`resumed` event, `reason: "llm_best"`);
- `ask` (v1.0.4: "Ask me, then continue after 5 minutes"): paused with `resume_reason: "llm_choice"`, a `warning`
  event `llm_choice` and the choice on the job (below) with `continue_at` = now + `ask_timeout_min`; `resume_at` is
  the earlier of `continue_at` and `reset_at`. Nobody answers by `continue_at` and the best model is not back: the
  job continues by itself with the next model (job option `llm_policy: "continue"`, a `resumed` event with
  `reason: "llm_choice_timeout"`); its lines are tagged as below and "Improve n lines" is offered later. The best
  model back first: it continues with the best model (`resumed`, `reason: "llm_choice"`). Without a next model
  there is no `continue_at` (it only waits). On the job:
  The job's `notice` then names the real reason: "Waiting for your choice: Google Gemini's free daily limit is used up.
  Continues with the next model at 13:05." (`llm_best`: "Waiting for the best language model: … Continues by itself at 13:30.").
  `reason`: `daily_limit` (its free daily quota is used up) · `minute_limit` (its per-minute limit) · `down` (it
  failed or is overloaded); `reason_text`: the same in words ("Google Gemini's free daily limit is used up",
  "… per-minute limit is reached", "… isn't answering right now"). Labels are model ids;
  the app shows friendly names ("GPT-OSS 120B on Groq", "Gemini 3.8 Flash").
  ```json
  "llm_choice": {"step": "dub script", "best": "gemini-3.8-flash", "best_grade": "best", "reason": "daily_limit",
                 "reason_text": "Google Gemini's free daily limit is used up",
                 "next": {"provider": "groq", "label": "groq/openai/gpt-oss-120b", "grade": "good"},
                 "others": [{"provider": "openrouter", "label": "openrouter/…", "grade": "good"}],
                 "reset_at": 1765400000, "continue_at": 1765390300, "policy": "ask"}
  ```
  (`null` otherwise).

The app asks once for all jobs waiting for this choice (one banner and one notification per batch) and answers each
job with the same choice ("Continue all with …", "Wait", or "Apply to all waiting videos" in the dialog).
`POST /v1/jobs/{id}/llm-choice {"choice": "continue" | "wait" | "provider", "provider": "<id>"}` answers it:
`continue` goes on now with the next model, `provider` goes on with that set-up provider first, `wait` keeps waiting
without the question (`resume_reason` becomes `llm_best`, `resume_at` the best model's `reset_at`). The answer holds for this job (job options `llm_policy`,
`llm_first`). 409 `no_choice` when the job is not waiting for one; 400 when the provider is not set up.

**Lines written by a lower-grade model.** `GET /v1/jobs/{id}/lines`: each line has `script_grade` (grade of the model
that wrote its script, absent when unknown) and `lower_grade` (bool: below the best model set up now, not skipped,
not rewritten by the user). Top-level `improve`: `{"count", "line_ids", "model", "grade"}` when a better model than
the one that wrote those lines answers right now, else `null`.
`GET /v1/jobs/{id}/improve` → the same plus `estimate` (as `GET …/redub`; `count: 0` when there is nothing).
`POST /v1/jobs/{id}/improve` → 202 + the job: a re-dub of only those lines (prepare writes them again with the best
model; the user's own fixes still win). 409 `job_busy` / `nothing_to_improve`.

**Translation style per series.** Stored in the series glossary; the default is what Kodama always did.
`GET /v1/series/{id}/style` (for a series not saved yet add `?name=<series name>`) →
`{"series": {"id", "name"}, "style": {"honorifics": "drop"|"keep", "register": "casual"|"formal",
"language": "mild"|"strong"}, "choices": {…}, "default": {…}, "redub": []}`.
`PUT /v1/series/{id}/style {"honorifics"?, "register"?, "language"?, "name"?}` saves it (`name` creates a series named
on the add-video card) and answers the same shape with `redub`: per finished episode of the series whose lines the
change can alter `{"job", "title", "line_ids", "count", "estimate"}` (honorifics: lines with an honorific in the
subtitle; register / language: every spoken line). It **never** re-dubs. The dub script and re-adapted lines
(`…/lines/{line}/adapt`) use the style; a changed style writes those lines anew on their next re-dub.
`POST /v1/series/{id}/style/redub {"jobs": [{"job", "line_ids"}]}` → 202 `{"jobs": [job, …]}` starts those re-dubs
(only after the user agreed to the estimate).

**"What happened?"** `POST /v1/jobs/{id}/explain` → `{"source": "llm" | "plain", "explanation", "steps": [..],
"provider", "sent": [lines]}`. The engine takes the last step's relevant log lines (≤ 40) and the job's plain error,
removes keys (every key set in the engine and known key / token shapes), tokens, emails, file paths, web addresses,
long ids and the video's and user's names, and asks the language model (any grade). `sent` is exactly what was sent.
No language model, or it fails: `source: "plain"` with the job's own message and "What to do" (nothing sent).

**Actions for Ask Kodama.** `GET /v1/actions` → `{"actions": [{"id", "method", "path", "description", "params"}]}`:
`set_translation_style`, `redub_for_style`, `improve_lines`, `explain_failure` — each one documented request above.

### M7e part 2: Ask Kodama and character voices

**`POST /v1/jobs/{id}/ask`** `{"text", "range": [from_s, to_s]?, "at_s"?, "allow_lower"?}` (video seconds) → a
**proposal**, nothing saved or run:
```json
{"reply": "I'll redo Jun's lines in the fight with more fire.",
 "proposal": [
   {"id": 0, "type": "lines", "lines": [41, 42], "change": {"new_take": true, "emotion": "fierce", "stronger_emotion": true},
    "label": "Re-do 2 lines of Jun (5:00-5:12), sounding fierce"},
   {"id": 1, "type": "name", "name": "Okabe", "say": "Oh-kah-beh", "lines": [3, 9], "label": "Say \"Okabe\" as \"Oh-kah-beh\" (whole series)"},
   {"id": 2, "type": "style", "style": {"honorifics": "keep", ...}, "series": "The Lantern Keeper", "lines": [3], "label": "…"},
   {"id": 3, "type": "voice", "character": "Tobin", "lines": [1, 4], "label": "Choose another voice for Tobin (whole series; 2 lines here)"}],
 "estimate": {…as GET …/redub, for every line the proposal re-dubs…} | null,
 "note": "" , "refused": {"message", "suggestion"} | null, "provider": "gemini-3.8-flash", "calls": 1,
 "best_unavailable": null | {…as job.llm_choice…}}
```
The language model (the user's whole fallback chain, like the other steps that only propose: v1 final; not a quality
step, so `best_unavailable` stays `null` today, and `allow_lower` is kept for older apps) can only use Kodama's fixed actions: `find_lines` (by time, character, text; results go
back to it), `edit_line`, `set_character`, `change_voice`, `keep_original`, `set_pronunciation`, `set_style`,
`redo_range`, `refuse`. Anything else is never run (a `note` says so). At most 3 LLM requests per request; a bigger
one stops with a short `note`. `lines` changes use the PATCH line fields; the app adds the ticked items to its pending
fixes (`style` = `PUT …/style` at Apply, then its lines re-dub; `voice` opens the voice choice below), and nothing runs
until Apply fixes. Out of scope (scenes, music, downloads, chat): `refused` with the closest thing Kodama can do.
A request that only says who speaks a line ("line 7 is Reyes, not Jun", "#7 should be Reyes") becomes a
`set_character` proposal for that line without a model (`provider: null`, `calls: 0`). When every model fails: 503
`llm_unavailable` naming each provider's real reason ("Kodama couldn't ask a language model: Google Gemini's free daily
limit is used up; Groq isn't answering right now."), never "busy".
`POST /v1/jobs/{id}/describe` (M5b) stays for older apps; the app no longer uses it.

**Character voices (per series, every future episode).** `GET /v1/series/{id}/voices` characters have `locked`
(the user chose or kept the reference). `GET /v1/series/{id}/voices/{character}/alternatives` →
`{"character", "locked", "reference", "alternatives": [{"id", "clips", "seconds", "episode", "text", "score"}]}`:
2–3 other voices of the character (the best clips of one episode each, not the current reference).
`GET …/voices/{character}/sample?clips=c_1,c_2` → a WAV sample of those clips. Choosing one:
`PATCH /v1/series/{id}/voices {"reference": {"character", "clips"}}` (locked from then on); "Keep this voice":
`{"lock": {"character", "locked": true}}` pins the current reference, `false` returns to the automatic choice.
A locked voice is shipped to the GPU with `always: true` and used for every line of that character (not only when
the episode has < 4 s of its own speech). The app then offers the re-dub of the episode's lines of that character
(`GET …/redub?line_ids=…` for the estimate).

### Dub quality: line checks, one suggested fix, clarity check
The dub script keeps meaning and natural English first; timing is fitted with time (silence borrowed before/after a
line, up to 0.4 s each side, never over another line; the voice up to 1.15× faster), not by cutting words. After the
voices are made, the GPU worker retakes lines that clearly fail a check (no voice, speech recognition heard mostly
other words, length far off): up to 2 more takes with another seed (timing problems also get more time), the best
take is kept, at most 15 % of a job's lines (the pre-flight includes the expected extra GPU time). Where Japanese is
still heard under the dub, the original is lowered more in that range. Only lines that still fail are reported.

`GET /v1/jobs/{id}/lines`: each line also has
- `checks`: the checks the line still fails after the GPU run (`[]` when fine): `no_voice`, `wrong_words`,
  `length` (far off its time even after the retakes), `timing`, `too_long`, `too_short`, `japanese_left`, and from the
  dub text itself `shortened` (a subtitle of 4+ words kept under 60 % of them), `name_lost`, `question_lost`.
- `suggested_fix`: `null`, or ONE fix the existing flow runs (PATCH the `fields`, then `POST …/redub`):
  `{"kind": "redub_more_time", "label": "Re-dub with more time", "fields": {"new_take": true, "more_room": true}}`,
  `{"kind": "redub_new_text", "label": "Re-dub with new text", "fields": {"dub_text": "<the subtitle's words>"}}`
  (the app may first ask `POST …/clarity` for a better proposal),
  `{"kind": "lower_original", "label": "Lower the original voice", "fields": {"lower_original": true}}`,
  `{"kind": "keep_original", "label": "Keep the original", "fields": {"skip": true}}`.
- `retakes`: how many automatic retakes the GPU made for this line (0 when none).

PATCH lines: new field `lower_original` (true: the original vocals are muted wider around the line and the
background −6 dB in that range; `false`/`null` removes it). A line with it carries `"lower_original": true` in its
`take`. It changes only the mix: the line's voice stays cached.

`POST /v1/jobs/{id}/clarity` (body `{}` or `{"line_ids": [3, 7]}`): runs the clarity check on a job's script (after
preparing or after a dub; no GPU) and proposes rewrites for the flagged lines in ONE batched language-model request
(none when nothing is flagged). Nothing is saved; apply a proposal with PATCH `dub_text` and a re-dub.
```json
{"checked": 42, "requests": 1, "model": "gemini-3.8-flash",
 "lines": [{"id": 12, "sub_text": "You heading home, Haru?", "dub_text": "Home?", "problems": ["shortened", "name_lost", "question_lost"],
            "available_s": 1.62, "proposal": "Heading home, Haru?"}]}
```
`proposal` is `null` when the model gave nothing clearer. Errors: `not_prepared` (400), `llm_unavailable` (503);
when only a lower-grade model answers, `best_unavailable` is set (as for Ask Kodama) and `lines` carry no proposals.

### Watch & review follow-ups: a fix for every problem, given voices, saved review work
**Every possible problem gets a suggested fix.** `checks` now lists every strong problem of a line (also the voice
checks `wrong_voice?`, `weak_voice_match`, `voice_mismatch`, `inconsistent_voice`, and `flat_emotion`, `weak_delivery`,
`loudness`, …), and `suggested_fix` is set whenever `checks` is not empty:

| Problem | `kind` | `label` | `fields` |
|---|---|---|---|
| `shortened`, `name_lost`, `question_lost` | `redub_new_text` | Re-dub with new text | `{"dub_text": "<subtitle>"}` |
| `no_voice`, `wrong_words`, `length`, `too_long`, `too_short`, `timing` | `redub_more_time` | Re-dub with more time | `{"new_take": true, "more_room": true}` |
| voice checks | `redub_voice` | Re-dub in Reyes's voice | `{"new_take": true, "voice_bank": true}` |
| voice checks, the speaker shown as "Voice N" (v1.0.5) | `redub_take` | Re-dub with a new take | `{"new_take": true}` |
| `japanese_left` | `lower_original` | Lower the original voice | `{"lower_original": true}` |
| emotion / delivery only | `redub_emotion` | Re-dub with stronger emotion | `{"new_take": true, "stronger_emotion": true}` |

`keep_original` (`{"skip": true}`) only when it is honestly best, always with a `reason` to show under the button:
several people speak at once (the line overlaps another speaker's line by 0.3 s or more: "Several people speak at
once, which can't be copied well.") or the automatic retakes already failed on a time problem ("Automatic retakes
already tried and couldn't fix this line."). Text problems come first (a retake can't fix the words).

PATCH lines: new field `voice_bank` (true: the line's next take uses its character's voice reference from the voice
bank, never the line's own clip; `false`/`null` removes it). A line with it carries `"voice_bank": true` in its `take`;
it enters only that line's cache key.

**Given voices.** A character with under 4 s of clean speech no longer keeps its lines' own short clips as the voice:
the GPU gives it the closest voice of this series' voice library (another character, by voice embedding), else the
closest built-in voice, and the series remembers it (new dubs and re-dubs use the same one). In `/lines` `voices`, such
a character has `"reference": {..., "source": "borrowed"}`, no `warning`, and
`"borrowed": {"from": "library" | "builtin", "name": "Saeki" | null, "label": "Saeki's voice from this series"}`.
`/lines` has `voices_note`: `null`, or `{"message": "3 minor characters had too little speech to copy, so Kodama gave
them matching voices.", "characters": ["Mira", "Referee", "Announcer"]}`, one grey line in place of the warnings.
`GET /v1/series/{id}/voices` characters have `given` (`"library:Saeki"`, `"builtin:voice_03.wav"` or `null`); for such a
character `…/alternatives` lists other characters' voices of the series, and `PATCH` `reference` with those clips
keeps that voice for it ("I don't like this voice"); `locked: false` returns to the automatic choice.

**Saved review work: `GET|PUT /v1/jobs/{id}/review`.** Watch & review saves its work in the job database the moment it
changes, so nothing is lost on going back to the Library, closing the window, quitting, a crash or an engine restart.
```json
{"fixes": {"12": {"...": "the app's fix for line 12: chosen fix, edited text"}},
 "names": {"Reyes": "Reyes-san"},
 "marks": [3, 17], "drafts": {"21": "half-typed text"}, "clarity_dismissed": true,
 "running": {"fixes": {"7": {"...": "as fixes"}}, "names": {}, "line_ids": [7, 9]},
 "queued": {"line_ids": [12], "at": "2026-12-11T10:20:00+00:00"},
 "fixes_waiting": 2, "updated_at": "2026-12-11T10:12:00+00:00"}
```
`fixes`, `names` and `drafts` are keyed by line id / name; what a fix holds is the app's (the engine checks only the
shape). `PUT` replaces the keys it sends and keeps the rest (send `{}` / `[]` / `false` to clear one); every key is
present in the answer. A successful `POST …/redub` moves `fixes` and `names` into `running` (the fixes being
re-dubbed, with the app's own labels; `null` when none) and clears `drafts`; `running` is cleared when that re-dub
ends. `queued`: the next batch waits for it (`"when": "after"`). Both are the engine's (a `PUT` keeps them). Marks and
`clarity_dismissed` stay. Deleting the job deletes it. Errors: `bad_request` (400) for unknown keys or wrong types.
Jobs (`GET /v1/jobs`, `/jobs/{id}`, events) have `fixes_waiting` (fixes + name fixes saved, 0 when none).

### `POST /v1/shutdown`
→ `{"ok": true, "message": "shutting down"}`, then the engine stops (see above).

### `WS /v1/events`
Auth: the header, or `{"token": "...", "since": <unix ts, optional: replay stored events after it>}` as
the first message. A wrong token gets an `error` event and close code 4401. After that, one JSON
object per event, for every job the engine runs:
```json
{"type": "hello", "job": null, "ts": 1796310821.1, "api": "v1"}
{"type": "state", "job": "j_6ada80", "ts": 1796310968.679, "state": "waiting_gpu", "previous": "preparing", "note": "prepared"}
{"type": "progress", "job": "j_6ada80", "ts": …, "stage": "dubbing", "chunk": 0, "chunks": 1, "eta_s": null, "message": "Colab (automatic, your Colab account): dubbing"}
{"type": "warning", "job": "j_6ada80", "ts": …, "code": "gpu_fallback", "message": "Colab could not run this job, so it runs on Kaggle.", "details": "Colab says your compute units / usage limit are used up. …"}
{"type": "error", "job": "j_88abe4", "ts": 1796310780.578, "error": {"code": "cancelled", "message": "You cancelled this job.", "action": "…"}}
{"type": "finished", "job": "j_6ada80", "ts": …, "output": "/Users/me/…/Lantern_Keeper_03_1330_dubbed.mkv", "partial": false}
{"type": "resumed", "job": "j_6ada80", "ts": …, "reason": "llm", "message": "Episode 2: continues now (the language model's daily limit has reset)."}
{"type": "shutdown", "job": null, "ts": 1796310822.331}
```
Every event carries `type`, `job` and `ts`. A `progress` event may carry a `message`.
Events of jobs driven by a separate `uv run job` process are not on this stream (they are in
the job store: `GET /v1/jobs/{id}/events`).

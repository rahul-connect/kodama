# app/ — Kodama, Flutter desktop app (macOS first)

The UI only. It starts the Python engine as a child process and talks to it **only** through
the API in `docs/API.md` (HTTP + one WebSocket on 127.0.0.1, Bearer token). No dubbing logic
here, no imports of engine code, no reading of engine files (`work/`, job zips, reports, `jobs.db`).
The one engine file the app reads is `engine.json` (port + token), as `docs/API.md` documents.
Need something new from the engine? Change `docs/API.md` first, then the engine and the app together.

## Run

```bash
cd app
flutter pub get
dart run build_runner build --delete-conflicting-outputs   # after changing any @riverpod code
flutter run -d macos                                       # starts `uv run engine serve` in the repo root
flutter test                                               # widget tests with a fake API
flutter analyze
# every screen at the minimum window size, wide and dark, on the real renderer → build/screens/*.png (look at them):
flutter test integration_test/screens_test.dart -d macos
# the review screen on the real engine + real player with a finished dub (read-only, no GPU):
flutter test integration_test/review_real_test.dart -d macos
# real end to end (real engine + Colab GPU, ~0.2 units, ~15 min); the open panel is the only stub:
flutter test integration_test/colab_e2e_test.dart -d macos
# dev install: release build with the repo path baked in → ~/Applications (uses the repo's engine)
tool/install_dev_app.sh
# M7b release: universal app with the engine's source + uv bundled, ad-hoc signed → build/dist/Kodama-mac.dmg
tool/build_release_mac.sh
# Windows (experimental, on a Windows PC): → build/dist/Kodama-Setup-windows.exe (needs Inno Setup 6)
pwsh tool/build_release_windows.ps1
```

Dev mode finds the engine by walking up from the app to the folder with `engine/pyproject.toml`
(or `$KODAMA_ENGINE_DIR`, or Settings → Engine) and `uv` in `~/.local/bin`, `~/.cargo/bin`,
`/opt/homebrew/bin`, `/usr/local/bin` (or Settings). The engine's PATH gets those folders too
(ffmpeg, the Colab/Kaggle CLIs).

Release builds (M7b, no repo): the app bundles the engine's source (+ `uv.lock`, a `BUILD` stamp) and uv
(`Kodama.app/Contents/Resources/{engine,bin/uv}`, Windows `<install dir>\{engine,bin\uv.exe}`). On first run the
wizard asks, then `RuntimeInstaller` installs into `<app-support>/runtime`: Python 3.12 (uv's own), `uv sync --frozen`
into `venv/`, ffmpeg (`python -m dubpoc.runtime_setup`), the Colab/Kaggle CLIs (`uv tool install`); a new app version
or build stamp updates it by itself. The engine then runs as `venv/bin/engine serve` with `DUBPOC_DATA_ROOT=<app-support>/data`.

## Structure (feature-first)

| Path | What |
|---|---|
| `lib/main.dart` | ProviderContainer, starts the engine, hands keys over, stops the engine on quit (`AppLifecycleListener.onExitRequested`). |
| `lib/app/` | `router.dart` (go_router: `/library`, `/settings`, `/settings/about`, `/review/:id` inside a ShellRoute; `/setup` outside), `shell.dart` (macos_ui window + sidebar + engine status), `window.dart` (minimum / start window size; `macos/Runner/MainFlutterWindow.swift` sets the same). |
| `lib/core/api/` | `models.dart` (Job, EngineEvent, ApiError, JobOptions: hand-written `fromJson`, only documented fields; exports `review_models.dart`: MediaInfo, ReviewLine, NameInfo, RedubEstimate, `flagText`), `engine_api.dart` (`EngineApi` interface + Dio `HttpEngineApi`), `engine_events.dart` (`EngineEvents` + `WsEngineEvents`: token as first message, reconnects with `since`). |
| `lib/core/engine/` | `runtime.dart` (M7b: `RuntimePaths` of a release build, `RuntimeInstaller` with progress steps, `appSupportDir()`), `engine_launch.dart` (where uv / the engine folder / `engine.json` are), `engine_supervisor.dart` (start or adopt, port+token, health check every 10 s via `GET /v1/keys`, restart after a crash (once by itself; a second crash within 10 min shows "Restart engine"), stop: `POST /v1/shutdown` → SIGTERM → SIGKILL), `engine_providers.dart`. |
| `lib/core/prefs/` | Non-secret settings in shared_preferences: output folder (default `~/Movies/Kodama`; M7a: `macos/Runner/MainFlutterWindow.swift` `PrefsMigration` copies the old AI Dub Studio settings once, an old output folder setting is kept), GPU order (first = default, rest = `gpu_fallback`), quality, setup done, engine paths, last engine pid. |
| `lib/core/ui/brand.dart` | Brand (`docs/brand/BRAND.md`): `Brand.light()/dark()`, `ErrorLine` / `ErrorPanel` (red + icon), `WarningLine` (orange + icon), `OkLine` (grey check), `KodamaMark`. M7b colour rules: primary buttons are ink (paper in dark) — `app_button.dart` `AppButton`, use it instead of `PushButton` (dialogs keep `PushButton`); vermilion only for the mark, the selected sidebar item (icon + `sidebarTint`), progress bars, focus rings; normal states neutral grey; colour only for problems. |
| `lib/core/platform/hardware.dart`, `words.dart` | M7b: the wizard's hardware check (`readHardware` → `assess`: Apple silicon macOS 13.5+, Intel Mac macOS 12+, Windows 10 1809+, 8 GB, 10 GB free; plain words, blockers keep Continue off); the few words that differ on Windows (PC, Credential Manager, File Explorer). |
| `lib/core/api/llm_models.dart` | M7d: `LlmInfo` / `LlmProvider` (`GET /v1/llm`), `LocalServer` (`GET /v1/llm/local`), `HealthInfo` / `HealthProblem` (`GET /v1/health`). |
| `lib/core/permissions/permissions.dart` | M7d (`docs/PERMISSIONS.md`): `explainOnce(context, ref, Perm.x)` shows Kodama's own screen before a system / Google prompt, once per install (pref); `isProtectedPath` (Desktop, Documents, Downloads, external drives); `BuildIdentity` + `KeychainGateCtl` (ad-hoc build updated → "Kodama was updated" before the first Keychain read; a refusal stops reads until Try again). |
| `lib/core/uninstall.dart` | M7d `Uninstaller`: lists (with sizes) and removes the runtime, data, Keychain items, helper models, the Kaggle stored copy, the Colab sign-in; never the output folder. Also run headless by `Kodama.exe --uninstall`. |
| `lib/features/settings/presentation/llm_section.dart`, `keychain_notice.dart`, `uninstall_sheet.dart` | M7d: Settings → Language models (order, on/off, key / server, model, Test, published limits, local servers "Use it"; also the wizard's choice); `KeychainNotice` (calm refusal / "Kodama was updated" note with Try again + Keychain Access steps); the "Uninstall Kodama…" sheet. |
| `lib/core/platform/recommend.dart`, `notify.dart` | M7d part 2: `recommend(SystemInfo)` → the wizard's suggested GPU order + language-model choice with a plain sentence why (from the engine's `local_gpu` check; applied once on the first run, never on "Run setup again"); `Notifications` (macOS: channel `kodama/notify` in `MainFlutterWindow.swift`, UserNotifications, no plugin; tests: `FakeNotifications`), `askNotificationsOnce` right after the first Dub (explainer `Perm.notifications` first); the queue controller notifies on `resumed` and `finished` events. |
| `lib/features/settings/presentation/local_gpu_panel.dart` | M7d "This computer": `localGpuProvider` (`GET /v1/gpu/local`), `LocalGpuPanel` under its row in Settings and the wizard (Download → an explainer with every item's size → `POST …/install`, progress polled every 2 s, failed + Download again, Remove); not offered → one line why. Settings shows the row only when the hardware check passes (`allGpuProviders` has `local`; `cloudGpuProviders` for defaults). |
| `lib/features/shell/repair_notice.dart` | M7d: `GET /v1/health` on every engine start → plain problems + "Repair" (`POST /v1/repair`, or the runtime reinstall for a broken runtime). |
| `lib/features/about/` | About Kodama (`/settings/about`, app menu → About): mark, name, descriptor, version, tagline, what it does, Why Kodama, Your data, responsible use, links (`repoUrl`), "Made by"; `AcknowledgementsScreen` (`/settings/about/acknowledgements`): every credit + licence (required attribution). |
| `lib/core/prefs/output_move.dart` | M7d fixes: `outputMoveProvider` (listened in `main.dart`): once, when the output folder was the old default ~/Movies/AI Dub Studio (or never set), `POST /v1/output/move` into ~/Movies/Kodama; pref `outputs_moved`. |
| `lib/core/ui/tick_box.dart` | The app's check box (whole row clickable, plain checked state in light and dark). Use it, not macos_ui's `MacosCheckbox`. |
| `lib/core/platform/desktop.dart` | Finder (`open -R`, `open`) and file/folder pickers (file_selector). |
| `lib/features/queue/` | Library/queue: `application/queue_controller.dart` (all jobs, live progress from events + a 5 s re-read while something runs, actions, remove / clear finished, thumbnails), `presentation/` (drop zone, staged files → Dub, "In progress" / "Finished" sections, job tiles: friendly title, path on hover, plain-language provider, percent + time left from `job.eta`; M7d: `preflightProvider` shows the pre-flight summary on a queued / preparing job when not all fits today, a job with `resume_at` says "continues by itself after 09:00" with a blue Waiting badge; M7d fixes: clean titles, "File missing" + Locate file… + Show log when `output_exists` is false). |
| `lib/features/review/` | Player + review (M5): `data/dub_player.dart` (`DubPlayer`: media_kit/mpv in the app, a fake in tests), `application/review_controller.dart` (media, lines, names; pending fixes collected locally; "Apply fixes" = PATCH lines + PATCH names + one `POST redub` of only the affected lines; estimate from `GET redub`), `presentation/` (video + timeline with chapters, flagged lines and the partial-dub marker; audio/subtitle/chapter menus; line list with play original / play dub alone, "only flagged" + "Show minor hints", inline fix editor; side by side when wide, stacked when narrow). M5b `quick_fix.dart`: the lines lane above the time bar (click / drag → `QuickMenu` → `QuickFixForm`), Ask Kodama (M7e part 2; was `DescribeBox`), `LineVersions` (play an earlier voice through `ClipPlayer`, revert); the controller keeps an Undo stack of the pending fixes. M5c: AI flags are not shown in the list or on the timeline by default (a good dub must not look bad): "Fix this line" opens a menu with one short "Possible problems: …" line (`problemsLine`) and the engine's suggested fix as one button (only that chip preselected), then the quick fixes, the editor and Ask Kodama; a quiet optional filter "Lines the AI suggests checking (N)"; Settings → "Show AI quality hints in the list" (pref `show_ai_hints`, off) adds a small neutral marker per line and grey timeline marks; no "…" on buttons in the line list; Ask Kodama is also in the timeline menu, prefilled with the time range (`askPrefill`); `SpeakerNotice` shows the engine's speaker / voice-reference warnings. M8a redesign: `review_screen.dart` (player left, resizable / hideable side panel, full screen via `Desktop.toggleFullScreen`, keyboard shortcuts on a `Focus` that ignores keys while a text field has focus), `player_panel.dart` (`SeekBar`: line ticks, hover label, click seeks, drag selects unless it starts on the playhead; controls with `MenuPick`s; `ShortcutsPopover`), `review_panel.dart` (`ReviewPanel` tabs Lines / Ask Kodama / Fixes; rows exactly `rowHeight` so following playback can compute offsets; `SpeakerNotice` with Details, the local reset time and the named-again offer; `FixesTab` + apply bar), `application/marks.dart` (M, per job, saved in the engine: `PUT …/review` `marks`). |
| `test/dub_quality_test.dart` | Dub quality in Watch & review (`docs/API.md` "Dub quality"): `ReviewLine.checks` / `suggestedFix` / `retakes` / `fixed`; the grey `FixedIcon` (pencil-check, "Fixed · n earlier versions") + the "Fixed" filter; the Fix menu says `problemsLine` ("Possible problems: no voice · unclear words (heard '…')") and offers the engine's suggested fix as one button (`suggested-<id>` → `addFixes`, `LineFix.suggested` = its button name, saved with the review work, never PATCHed); no chip is highlighted until the user clicks one; Fixes tab rows say what changes by the fix buttons' names ("Re-dub with more time", "Re-dub in Yujin's voice", "Wrong words → …") with Original / Current dub / Edit / ✕ (`removeFix`), a click jumps; older dubs: `Review._checkClarity` (`POST …/clarity`) → `ShortenedNotice` "n lines were shortened too much. Rewrite them?" (pref `clarity_dismissed_<job>`). Screens: `--plain-name "dub quality screens"`. |
| `test/review_work_test.dart` | Watch & review follow-ups: "Suggested fix:" + pencil for every possible problem (`ReviewState.suggestion`: the engine's, else the clarity proposal), the `reason` under "Keep the original"; ONE status icon per row (blue pencil `pending-<id>` · `FixedIcon` grey / orange when `ReviewState.problem` remains · neutral circle `problem-<id>` "Possible problem", always shown · else the lower-grade arrow); `VoicesNoteLine` (grey, Change… → `showVoiceChoice`); review work saved in the engine (`GET\|PUT /v1/jobs/{id}/review`): the controller restores fixes / name fixes / drafts in `build` and saves on every change (`listenSelf`), the editor saves half-typed text ~1 s after typing (`saveDraft`; reopening opens that editor), `Marks` live in the engine (old prefs marks moved once), the dismissed clarity offer too; Library card "n fixes waiting" (`job.fixesWaiting`). Screens: `--plain-name "review work screens"`. |
| `test/needs_choice_test.dart` | The best-model question wherever the user is: `ChoiceBanner` (orange, Choose…) as Watch & review's progress banner and `NeedsChoiceBanners` at the top of every other screen (`app/shell.dart`), `BackgroundController._askChoices` (window closed / behind: notification "Kodama needs your choice" with action `choice:<job>` → `showLlmChoice`, one Dock bounce, never forces the window; menu line "Needs your choice"), `showLlmChoice(context, ref.read, job)` sized to its content, `modelName` (friendly model names everywhere), `QueueController.answered` clears the orange warning at once. Re-dubs of fixes on a finished dub (`job.redubFixes`, `fixesQueued`): Library card keeps Watch & review + Pause + Cancel, badge "Re-dubbing", "Re-dubbing 6 fixes · 2 more waiting"; Fixes tab shows the running fixes by their own names + "Re-dubbing…" (`ReviewState.runFixes` / `runIds`, locked: `locked-<id>`), new fixes stay editable and "Apply when this finishes" queues them (`apply(after: true)`). |
| `lib/features/voices/` | The series voice library is automatic (no screen since M7a; Settings → Advanced "Saved character voices: <size> · Clear"). `voice_tools.dart` `VoiceTools`: one character's saved voice, reached only from Fix → Wrong voice: Sample, Rename, Merge, "Use a different reference" (Automatic is the default). The Library asks `POST /v1/series/guess` for each added file and shows "Series: … · recognised from the file name" with Change (known series or a new name) → job option `series`. M6b: the add-video card also asks `POST /v1/source` per file and shows what it is dubbed from ("Japanese audio · English subtitles"), the lower-quality note, why an English video is not dubbed, "Any language → English for now", and the "Only English subtitles (no dub)" option (`mode: subtitles`); job tiles say where the English came from, show "Waiting" (never a percent) whenever the engine says `waiting`, a short provider notice with Details, and "Move to Colab". M6c: the list runs in the engine's `run_order`; a waiting job shows its place (`job.queue`: "Next on Colab", "2nd in queue, about 25 min"). |
| `lib/features/setup/` | First-run wizard (`/setup`, opened while `setup_done` is false; Settings → Run setup again): scan (M7b: the app's own hardware check, then `GET /v1/system` for graphics + ffmpeg; `runtime_install.dart`: the install panel, also in the engine banner, Show log, Try again) → plan (Colab / Kaggle / Manual / this computer, with what each needs) → keys + Colab sign-in → check (`POST /v1/providers/{id}/test`). |
| `lib/core/platform/bookmarks.dart`, `lib/core/ui/near_tooltip.dart` | M8b: a moved dub is followed (macOS bookmark per output through channel `kodama/bookmarks` in `MainFlutterWindow.swift`; Windows: the engine's file ID); "Video deleted" + Remove for one in the Trash, "Locate file…" only when lost; a dropped Kodama dub reconnects to its job ("Prepare again" when its cache was cleared). `NearTooltip`: tooltips right next to their button. Keys: ONE Keychain item `keys` (JSON) so macOS asks at most once. Errors show `details` only behind "Details". Tests: `test/m8b_test.dart`. |
| `lib/core/platform/background.dart`, `lib/features/shell/background_controller.dart` | M8c: `BackgroundHost` (channel `kodama/background`: `keepOnClose`, `tray`, `show`, `hide`; actions `open` / `pauseAll` / `quit`) — macOS `Background` in `MainFlutterWindow.swift` (menu-bar item, `performClose` hides the window, accessory policy while hidden, Dock reopen in `AppDelegate`), Windows `flutter_window.cpp` (tray icon, `WM_CLOSE` hides; untested). `BackgroundController` (read in `main.dart`): keep-on-close while a job `keepsKodamaBusy`, one menu line per job, Pause all (`POST /v1/jobs/pause-all`), the quit question ("Keep running in the background" / "Pause and quit") from Cmd-Q (`onExitRequested`) and the menu; dialogs use `rootNavigatorKey`. Job tiles: `resume_reason` internet / disk ("Free up space" → `/settings/storage`) / battery / restart, `job.activity` ("Uploading part 2 of 9"); Settings → General "While dubbing" (`GET\|PUT /v1/lifecycle`); a failure notifies. Tests: `test/m8c_test.dart` (`FakeBackgroundHost` in `fakeScope`). |
| `lib/core/api/m7e_models.dart`, `lib/features/queue/presentation/m7e_dialogs.dart`, `lib/features/voices/style_sheet.dart` | M7e part 1: grade badges ("Best quality", "?" when untested) + "When the best model isn't available" (`MenuPick` `llm-fallback`) in `llm_section.dart`; a job with `llm_choice` shows "Choose…" → `showLlmChoice` (continue with the next model + grade / wait until the reset / another provider); a failed job has "What happened?" → `showWhatHappened` (explanation, steps, "What was sent"); the add-video series line has "Translation style" → `StyleForm` (save, then the re-dub offer with its estimate; never automatic); Watch & review marks lower-grade lines (`lower-<id>`) and `ImproveNotice` offers "Improve n lines" (`ReviewController.improve`). Tests: `test/m7e_test.dart`. M7e part 2: `review/presentation/ask_kodama.dart` (`AskKodamaTab` + `AskSession` kept by the panel; `AskExamples`: the placeholder and 3 example chips from the job's named speakers (generic ones like Boy / Girls skipped) and line times, another set each time the tab opens, a chip only fills the box (tests: `test/ask_examples_test.dart`); `askPrefill` from a seek-bar range or a line's Fix menu; replaces DescribeBox; ticked items → `addFixes` / `addStyle` (a style saved only at Apply)), `voices/voice_choice.dart` (`showVoiceChoice`: other voices with samples, Use this voice → series reference + re-dub offer as pending fixes, Keep this voice / Choose automatically); `VoiceTools` shows the locked state + "I don't like this voice". Tests: `test/m7e2_test.dart`. |
| `lib/features/settings/` | Keys in the Keychain (`data/keys_store.dart`), `application/key_handover.dart` (`PUT /v1/keys` on every engine start and after Save), `presentation/provider_widgets.dart` (key row with Keychain/.env/Missing badge + Test, Colab sign-in panel; shared with the wizard), the Settings screen (accounts and keys, GPU order with fallbacks, M6c "Use Kaggle in parallel when the queue is long" (pref `kaggle_parallel`, on → job option) and the engine's GPU settings (`GET|PUT /v1/gpu/settings`: keep the GPU 10 min, warm up on the first fix; both off, with the idle cost; the review controller calls `POST /v1/gpu/warmup` once per review), output folder + quality, storage + cleanup, engine status, collapsed Advanced). M7c `gpu_cache_section.dart`: "Speed up GPU setup", one switch per provider (off), the space the stored copy uses, Delete (with a confirmation), plain problem notes; Colab shows "Not available yet" with the engine's reason (switch disabled). Tests: `test/gpu_cache_test.dart`. |
| `lib/features/shell/` | Engine banner (what happened + what to do + Restart) and `EngineStatusDot` (sidebar + Settings → Engine: green running / orange starting / red stopped · Restart, hover explains the engine). |
| `test/` | `fakes.dart` (FakeEngineApi with `demoApi()` / demo lines, FakeEvents, FakeDesktop, FakeKeysStore, FakePlayer), `queue_screen_test.dart` (library states), `setup_and_settings_test.dart` (wizard, Settings), `review_screen_test.dart` (player, line play, fixes → one re-dub, minor hints, undo, partial marker, every screen at the minimum and a wide window size), `quick_fix_test.dart` (timeline click / range → each quick fix → one Apply, describe → confirm, versions + revert, at 1000×680), `new_episode_fixes_test.dart` (AI notes + preselected fix, quiet filter, hints setting, Fix menu, describe prefill, speaker warnings, clip end time, no percent while waiting for the GPU), `any_video_test.dart` (M6b add-video card: source lines, English-only, subtitles only, 1000×680; waiting badge on Kaggle, notices, Move to Colab; M6c queue places + run order, Kaggle-in-parallel off, warm-up on the first fix, the GPU settings), `voices_test.dart` (VoiceTools: sample, rename / merge / reference / automatic; the series control when adding a video), `brand_test.dart` (M7a: About and Library cards in light and dark at 1000×680, wizard first screen, sidebar header + accent, ink/paper primary buttons, saved voices + Clear, Keychain migration incl. read-back), `install_test.dart` (M7b: hardware check, the install panel, `RuntimeInstaller` steps / version stamp / plain failures), `m7d2_test.dart` (M7d part 2: recommendation, wizard on an NVIDIA PC / 16 GB Mac / the 8 GB M1, download explained then asked, Settings row, quota waits + partial + pre-flight on job tiles, notifications once), `m7d_fixes_test.dart` (clean titles, "File missing" + Locate file…, the old output folder move, engine dot colours, Settings tabs in a release build), `watch_review_test.dart` (M8a: layout at 1000×680, tabs, resize, hide, full screen, shortcuts, seek-bar hover / click / drag, a 2 h fake line list that follows playback, filters, the quota speaker warning + named-again offer), `review_helpers.dart` (openLine, tab, pickMenu), `m7d_test.dart` (M7d: LLM settings, no-LLM / no-GPU plain states, permission screens once, Keychain refusal + update gate, repair, uninstall, at 1000×680). |
| `tool/install_dev_app.sh` | Builds a release app with `--dart-define=KODAMA_ENGINE_DIR=<repo>` and copies it to `~/Applications`. |
| `integration_test/` | `screens_test.dart` (screenshots of every screen: minimum size, wide, dark; Watch & review alone with `--plain-name "review screens: min"`), `review_real_test.dart` (real engine + player, read-only), `colab_e2e_test.dart` (the real app dubs the 1330 clip on Colab). |

## State management

- Riverpod 3 with code generation (`@riverpod` / `@Riverpod(keepAlive: true)`); generated files are
  `*.g.dart` next to their source (committed; regenerate with build_runner).
- Chain: `engineSupervisorProvider` → `engineStatusProvider` (stream) → `engineConnectionProvider`
  (port + token, null while down) → `engineApiProvider` / `engineEventsProvider` (null while down)
  → `queueProvider`, `keyHandoverProvider`. A new engine (restart) gives a new connection and
  everything below rebuilds by itself.
- Tests override `engineApiProvider`, `engineEventsProvider`, `engineStatusProvider`,
  `desktopProvider` and `sharedPrefsProvider`; nothing in a widget test starts a process.
- UI widgets (`QueueView`, `SettingsView`) have no window chrome, so they can be pumped alone.

## Keys

Gemini / Groq / Kaggle keys live only in the macOS login Keychain (flutter_secure_storage with
`usesDataProtectionKeychain: false`, so no keychain-access-groups entitlement or provisioning
profile is needed). The app sends them to the engine with `PUT /v1/keys` after every engine
start; the engine keeps them in memory. They are never in shared_preferences, a log, a command
line or the process environment the app builds. The engine answers only where each key comes from.
Keychain items live under the service "Kodama"; `KeysStore` moves old "AIDubStudio" items once and deletes each old
item only after the new one reads back (macOS only). Windows: flutter_secure_storage keeps its AES key in Credential
Manager and the encrypted values in the app's folder. Builds signed with the stable certificate (`tool/make_signing_cert.sh`) keep Keychain access across
updates; ad-hoc builds make macOS ask once after each rebuild, and the app says so first (Keychain gate).
M7d adds OpenAI / Anthropic / OpenRouter / custom-server keys, stored the same way.

## Window size and layout

The window cannot be smaller than `AppWindow.minSize` (1000×680). Every screen must work there and wide,
in light and dark: rows that hold a field plus buttons switch to a stacked layout when narrow (`LayoutBuilder`),
button groups are `Wrap`s, and macos_ui popup buttons are never squeezed (they overflow; keep labels short).
`review_screen_test.dart` fails on any overflow at both sizes; after a UI change also run
`integration_test/screens_test.dart` and look at the PNGs.

## UI wording

Plain words in normal text ("Running on your Colab", "about 10 min left"); no CLI command names
outside Settings → Advanced. Engine errors are shown as they come (message + "What to do"); since M7a the engine sends them in plain words without file paths, job ids or commands, and a failed job has "Show log" (`GET /v1/jobs/{id}/log`). The fix flow is called "Fix" (pencil icon); the Kodama two-arc mark is reserved for "Ask Kodama". Buttons: `core/ui/app_button.dart` — `AppButton` (primary ink / `secondary` bordered, optional `icon`), `TextBtn`, `IconBtn` (always a tooltip), `MenuPick` (compact menu with an icon); no "▶" characters, no PushButton outside alert dialogs. A cancelled job shows "Cancelled" (grey), a failed one "Failed" (red, with an icon).

## Entitlements (macOS)

App Sandbox is **off** in both `DebugProfile.entitlements` and `Release.entitlements`. Why:
- the app must start `uv`/Python (and through them ffmpeg and the Colab/Kaggle CLIs) from the
  user's own tool folders; a sandboxed app can only run helpers inside its own bundle;
- the user drops videos from anywhere and picks any output folder; the engine (a separate process)
  reads and writes those paths, which security-scoped bookmarks of the app would not cover;
- the API is 127.0.0.1-only and token-protected, so no network entitlements are needed unsandboxed.
The app is distributed outside the Mac App Store (Developer ID + notarization with the hardened
runtime, M7). Debug keeps `com.apple.security.cs.allow-jit` for the Dart VM.

## Rules

- The app talks to the engine only through `docs/API.md`. Never parse engine output other than
  the documented first stdout line / `engine.json`.
- Show engine errors as they come (`message` + "What to do: `action`"); don't rewrite them.
- Colours (`Brand`): blue = working (Dubbing, Waiting), grey = done / nothing to report, green = only the engine's running dot, orange = warning, red = error / failed, vermilion = brand only (mark, selection, progress bar).
- Settings is in tabs (`SettingsView(initialTab:)`: General · AI services · Storage · Advanced); developer-only fields show only in development builds (`runtimePathsProvider` is null). Job titles: `cleanTitle` in `models.dart`; the file name on hover.
- Quitting the app stops an engine this app started (local steps pause; remote GPU runs go on and
  are re-attached by the next engine). An engine started by someone else (e.g. a terminal) is
  used but left running.
- Never touch user data at the repo root (`input/ work/ output/ glossary/ settings/ .env`).

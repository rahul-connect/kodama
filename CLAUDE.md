# Kodama — monorepo

Turns a user's video into an English dub (voice and emotion of each character kept).
The product spec is `docs/PRODUCT_SPEC.md`. Work on **one milestone per session** (§7) and read
the relevant spec section first.

## Parts

| Path | What it is |
|---|---|
| `engine/` | Python engine, package `kodama_engine` (uv workspace member). The Mac-side CLI: `prepare`, `assemble`, `remix`, `evaluate`, `speakers`, `gemini-check`, `job`, and the API server `engine serve`. Also the GPU worker in `engine/colab/`. See `engine/CLAUDE.md`. |
| `app/` | Flutter macOS app (M4): starts the engine, keys in the Keychain, library/queue with live progress. No dubbing logic. See `app/CLAUDE.md`. |
| `docs/PRODUCT_SPEC.md` | What we build (v1 = 1.0.0, as it is), principles, milestone status. |
| `docs/HISTORY.md` | Every finished milestone in detail (moved out of the spec). |
| `docs/ACKNOWLEDGEMENTS.md` | Every model and tool, its licence and link; licence flags; weights are only downloaded at runtime. |
| `LICENSE` | MIT (Kodama's own code). |
| `website/` | The one-page website (static HTML + CSS, light/dark, no build step); `CHANGELOG.md` the release notes. |
| `docs/API.md` | The engine ↔ app contract (v1, implemented in M3). |
| `docs/PERMISSIONS.md` | M7d: every system / Google prompt, when and how often, the Kodama screen before it, what happens on a refusal; the Keychain signing trade-off. |
| `docs/POC_SPEC.md` | The original proof-of-concept spec (history). |
| `input/ work/ output/ glossary/*.json settings/ .env` | User data at the repo root (all gitignored; `glossary/README.md` is the only tracked file there). **Never delete or rewrite these** as part of code changes. |

## The one rule between engine and app

The engine and the app talk **only** through the API documented in `docs/API.md`
(local HTTP/WebSocket on 127.0.0.1 with a token). The app never imports engine code or reads
engine files (`work/`, job zips, reports). The engine never contains UI. To change the
contract, update `docs/API.md` first, then both sides in the same change.

## Run and test (from the repo root)

```bash
uv sync                      # root pyproject.toml is the uv workspace; engine/ is a member
uv run prepare --full        # or --start 00:13:30 --duration 80
uv run assemble              # newest *_results.zip from output/, Drive or ~/Downloads
uv run remix --cache <dir> | uv run evaluate <mkv> | uv run speakers
uv run job create <video> && uv run job estimate <id> && uv run job start <id>   # M1 job store
uv run job import-results <id> <results.zip>                                    # after the notebook
uv run job start <id> --gpu colab     # or kaggle: runs remotely, imports by itself (M2); start again re-attaches
uv run engine serve          # M3 local API (docs/API.md): 127.0.0.1, token in <app-data>/engine.json
cd app && flutter test       # app widget tests (fake API); flutter run -d macos starts the engine itself
app/tool/install_dev_app.sh  # checks Xcode/CocoaPods/Flutter/uv, builds, signs, installs into /Applications (dev: uses this repo's engine)
scripts/install.sh           # the Terminal install of the latest release (curl … | bash): DMG + SHA-256 from Releases
app/tool/build_release_mac.sh  # universal Kodama-macOS.dmg that works without this repo (app/build/dist/)
app/tool/make_signing_cert.sh  # M7d, once per Mac: the stable self-signed signature (Keychain access survives updates)
uv run pytest                # regression test: prepare -> fake-TTS worker -> assemble (no GPU, no LLM)
```

- Engine changes must keep `uv run pytest` and the evaluator passing.
- No PyTorch on the Mac (Kodama must run on an 8 GB Mac). It is blocked by the `override-dependencies` setting in the
  root `pyproject.toml`. mlx-whisper, faster-whisper (CTranslate2) and ONNX are fine.
- `.github/workflows/`: CI (engine tests + flutter analyze/test on macOS and Windows), the release on tags `v*`
  (ad-hoc `Kodama-macOS.dmg` + `Kodama-Windows.zip`, notes = that version's section of `CHANGELOG.md`; no secrets)
  and the website (`website/` → GitHub Pages on push to main). Public: github.com/rahul-connect/kodama.
- `README.md` screenshots (`docs/media/`, invented data only; thumbnails and the video frame are the drawn scenes of
  `docs/media/scenes/`, made by `make_scenes.py`): `cd app && KODAMA_SHOTS=../docs/media flutter test
  integration_test/readme_shots_test.dart -d macos`. The website uses copies in `website/img/shots/` (PNG + WebP).
  The demo (`docs/media/demo.mp4` + `demo.gif`, silent, light theme, same fake data) is recorded from the app by
  `app/tool/make_demo.sh` (`integration_test/walkthrough_test.dart`); Pages publishes the MP4 with the website.
- Keys (`GEMINI_API_KEY`, `GROQ_API_KEY`; M7d also `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`,
  `CUSTOM_LLM_API_KEY`) live in `.env` locally (dev), the app's Keychain items and Colab Secrets. They
  never go into a job zip, a log or a commit.
- Keep summaries short; put long outputs in files.
- **Real GPU tests use only the 60–120 s test clips below, never full episodes.**
- **Commit at the end of every milestone** (git, branch `main`): one commit per milestone, after
  `uv run pytest` and `flutter test` pass and the §7 status line is updated. Message: `M<n>: <what>` + a
  short body. Never commit user data or `.env` (check `git status` before committing).

## Test clips

`input/` holds a few episodes of one Japanese series with English text subtitles (no English dub). For real GPU
runs use only these short dialogue scenes (several characters, no opening or ending song):

| Clip | Where | What |
|---|---|---|
| The 80 s test clip | episode 1, `--start 00:13:30 --duration 80` | three characters talking (the default clip) |
| A 100 s clip | a second episode, `--start 00:02:38 --duration 100` | four characters talking |
| A 90 s clip | a third episode, `--start 00:10:40 --duration 90` | advice between rounds + commentators |
| A 100 s clip | a fourth episode, `--start 00:04:20 --duration 100` | three characters + commentators |

The third and fourth files are the same episode in two releases (different subtitle translations); one has an
audio track without a language tag (the engine uses the first audio track).

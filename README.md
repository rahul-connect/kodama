<p align="center">
  <img src="docs/brand/kodama-mark.svg" width="96" alt="Kodama mark">
</p>

<h1 align="center">Kodama</h1>

<p align="center"><b>Emotion-aware video dubbing</b><br><i>Different language. Same emotion.</i></p>

<p align="center">
  <a href="https://github.com/rahul-connect/kodama/releases/latest/download/Kodama-macOS.dmg">Download for Mac</a> ·
  <a href="https://github.com/rahul-connect/kodama/releases/latest/download/Kodama-Windows.zip">Download for Windows</a> ·
  <a href="https://rahul-connect.github.io/kodama/">Website</a>
</p>

<table align="center"><tr><td>

**First time on a Mac:** macOS will say it can't verify Kodama, because it's a free app that isn't notarized by
Apple. Click **Done**, then open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
You only do this once.

<img src="docs/media/first-open/open-anyway.png" width="360" alt="System Settings → Privacy &amp; Security: &quot;Kodama&quot; was blocked to protect your Mac, with the Open Anyway button">

**First time on Windows:** SmartScreen may say "Windows protected your PC". Click **More info → Run anyway**.

</td></tr></table>

**Prefer Terminal?** On a Mac:

```bash
curl -fsSL https://raw.githubusercontent.com/rahul-connect/kodama/main/scripts/install.sh | bash
```

It downloads the latest DMG from GitHub Releases, checks its SHA-256, puts Kodama in Applications (replacing an
older copy) without the "can't verify" stop, and opens it. [Read the script](scripts/install.sh) first if you like.

<p align="center">
  <a href="docs/media/demo.mp4"><img src="docs/media/demo.gif" width="800"
     alt="Kodama in 20 seconds: add a video, Dub, watch the progress, then Watch & review: the lines follow playback, one line is fixed and the fix applied"></a>
</p>


## What Kodama does

Kodama is a desktop app that turns a video in another language into an **English dub**. It keeps each
character's own voice and the emotion of every line. You add a video with subtitles (or without: Kodama can
transcribe and translate). Kodama writes an English script that fits the timing, makes the new voices on a free
GPU in **your own** Google account, and saves a new video file. The original audio and subtitles are kept as
extra tracks.

Kodama began as a way to enjoy anime beyond the language barrier. It works with videos from anywhere.

### Key features

- **Voices that match.** Each character is dubbed in a voice cloned from their own lines (IndexTTS2), with the
  emotion of the original line.
- **A script that fits.** The English lines are written to fit the time each character speaks, keeping names,
  questions and meaning.
- **Watch & review.** Watch the dub, play any line in the original or the dub, and fix what you don't like:
  wrong voice, wrong words, too fast, cut off, wrong emotion. Or ask Kodama in your own words. Only the fixed lines
  are re-dubbed.
- **Series memory.** Character voices, name spellings and pronunciations carry over to the next episode.
- **A queue that looks after itself.** Long videos run in parts. Kodama waits for free limits to reset, pauses
  on low disk or a lost connection, and goes on by itself.
- **Your files, your accounts.** No Kodama server and no account with us. See [Privacy](#privacy).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/review-dark.png">
    <img src="docs/media/review-light.png" width="820" alt="Watch & review: the player and the list of dubbed lines">
  </picture>
</p>

### How it works

```mermaid
flowchart LR
  V[Your video<br>+ subtitles] --> P[Prepare<br><i>on your computer</i><br>lines, speakers,<br>English script]
  P --> G[Voices<br><i>your Colab / Kaggle GPU</i><br>separate music, clone voices,<br>check every line]
  G --> A[Assemble<br><i>on your computer</i><br>mix and save]
  A --> D[English dub<br>.mkv]
  D --> R[Watch & review<br>fix any line]
  R -. only the fixed lines .-> G
```

1. **Prepare** (your computer): reads the subtitles, finds who speaks when, and has a language model write the
   English script (Gemini by default, with your own free key).
2. **Voices** (a GPU in your own account): separates the voices from the music and effects, makes each English
   line in the character's voice (IndexTTS2), and checks every line with Whisper. It retries bad takes.
3. **Assemble** (your computer): mixes the new voices over the original music and effects and saves an MKV with
   English audio and subtitles first and the original tracks kept.

## Requirements

- **macOS** on Apple silicon (macOS 13.5 or later) or Intel (macOS 12 or later), 8 GB of memory, 10 GB free.
- **Windows** 10 (1809) or later: an early build, less tested than the Mac app.
- A free **Google account** for Colab (the GPU). A Kaggle account works too.
- A free **Gemini API key** from [Google AI Studio](https://aistudio.google.com/apikey). Groq, OpenAI, Anthropic,
  OpenRouter or a local model also work.

## Install

Download the latest version from [GitHub Releases](https://github.com/rahul-connect/kodama/releases/latest):

- **Mac:** open `Kodama-macOS.dmg` and drag Kodama to Applications.
- **Windows:** unzip `Kodama-Windows.zip` and run `Kodama.exe`.

**The Mac app is not notarized** (it is signed, but not with a paid Apple Developer ID), so macOS stops it the
first time:

1. Open Kodama. macOS says it can't check it for malicious software. Click **Done** (or **Cancel**).
2. Open **System Settings → Privacy & Security**, scroll down to *"Kodama" was blocked…* and click **Open Anyway**.
3. Confirm with your password or Touch ID, then click **Open**.

You do this once per version. **The Keychain asks once after each update**: Kodama keeps your keys in the macOS
Keychain, and because each update has a new signature, macOS asks again whether Kodama may read them. Click
**Always Allow**. Kodama tells you before it happens. Details: [docs/PERMISSIONS.md](docs/PERMISSIONS.md).

Windows may show SmartScreen ("Windows protected your PC"): click **More info → Run anyway**.

## First run

A short setup guides you:

1. Kodama checks your computer and installs its tools (Python, ffmpeg; about 1 GB, once).
2. You choose where voices are made: **Google Colab** (recommended), Kaggle, or by hand with the notebook.
3. You paste your Gemini key and sign in to Colab in your browser.
4. A quick test checks that everything works.

Then drop a video into the Library and click **Dub**. Kodama shows the estimate before it starts.

## Costs

Kodama is free and has no paid plan. The GPU and the language model run in your own accounts:

| | Free tier | Typical use |
|---|---|---|
| **Google Colab** | Some free GPU time, which varies by day | A short clip uses about **0.2 compute units**; a 23-min episode about **1.5** |
| **Kaggle** | About 30 GPU hours a week | Kodama shows each video's GPU time before it starts |
| **Gemini** | A daily free request limit | One episode fits easily; when the day's limit is used up, Kodama waits for the reset or uses another model |

Colab compute units can also be bought from Google (Pay As You Go). Kodama shows each job's GPU estimate before it
starts and warns before a large batch.

## Limits

- **English output only** for now. The source can be in any language Whisper understands; subtitles help.
- **Mac first.** The Windows build is early.
- The dub is an AI imitation. Most lines sound right; some need a fix in Watch & review.
- Voices are made on a cloud GPU (or a capable NVIDIA PC / Apple silicon Mac with 16 GB, experimental), not on an
  8 GB Mac.

## Privacy

- No account, no Kodama server, no tracking: Kodama runs on your computer.
- The audio is processed only in your own GPU account (Colab or Kaggle) or on your computer.
- Only the text (subtitles and the English lines) goes to the AI service you chose, with your own key.
- Your keys stay in your computer's secure key store (the macOS Keychain, Windows Credential Manager). They never
  go into a job file, a log or a command line.

## Responsible use

Kodama uses voice cloning to imitate the voices in a video. Please use it responsibly:

- Use it for personal viewing of videos you have the right to watch.
- Don't publish or share dubbed copies.
- Don't use cloned voices to impersonate anyone.

AI-generated speech is an imitation, not the original actors' performance.

## Licences

Kodama's own code is under the [MIT licence](LICENSE). The models it downloads at runtime have their own
licences, and some of them limit what you may do with the dubs:

- **Dubs are for personal, non-commercial use.** IndexTTS2 (the voices) is under the bilibili Model Use License,
  and MaskGCT (one of its parts) is CC BY-NC 4.0 (non-commercial). The licence of the vocal separation model is
  not stated.
- Model weights are never part of Kodama's code or releases; they are downloaded from their publishers when needed.
- Every model and tool, its licence and link: [docs/ACKNOWLEDGEMENTS.md](docs/ACKNOWLEDGEMENTS.md).

## Uninstall

- **Mac:** in Kodama, open **Settings → Advanced → Uninstall Kodama…** first. It lists and removes its tools, data,
  Keychain items and the copies it stored in your GPU accounts, then quits and moves Kodama itself to the Bin. Your
  dubbed videos stay. (Dragging the app to the Bin alone leaves those behind.)
- **Windows:** **Settings → Advanced → Uninstall Kodama…**, then delete the unzipped folder.

## Build from source

Build and install your own Kodama.app into /Applications (Mac):

```bash
git clone https://github.com/rahul-connect/kodama.git
cd kodama
bash app/tool/install_dev_app.sh
```

It needs:

- **Xcode** from the App Store, with its command line tools (`xcode-select --install`);
- **CocoaPods** (`brew install cocoapods`);
- **[Flutter](https://docs.flutter.dev/get-started/install/macos)** (stable);
- **[uv](https://docs.astral.sh/uv/)** (`curl -LsSf https://astral.sh/uv/install.sh | sh`);
- **ffmpeg** to dub (`brew install ffmpeg`).

The script checks these first and says what is missing and how to install it (`--check` only checks). It signs the
app with a local self-signed certificate it makes once (macOS asks for your login password to trust it), so
rebuilds keep Keychain access; if that fails, it signs ad hoc. This build runs the engine from your checkout.

For development:

```bash
uv sync                       # the Python engine
uv run pytest                 # engine tests (no GPU, no network)
cd app && flutter test        # app tests (fake engine)
flutter run -d macos          # the app; it starts the engine from this folder
```

CI runs the engine and app tests on macOS and Windows (Python 3.12). Windows is early: its test jobs are
allowed to fail and don't block a build, and some tests still fail there.

Release builds: `app/tool/build_release_mac.sh` (universal, ad-hoc signed `Kodama-macOS.dmg`) and, on Windows,
`pwsh app/tool/build_release_windows.ps1` (`Kodama-Windows.zip`). GitHub Actions builds both on a `v*` tag.

## Project structure

| Path | What |
|---|---|
| `engine/` | The Python engine (`kodama_engine`): prepare, assemble, evaluate, the job queue and the local API. `engine/colab/` is the GPU worker and the notebook. |
| `app/` | The Flutter desktop app. It talks to the engine only through the local API. |
| `website/` | The project website (GitHub Pages). |
| `docs/` | [Product spec](docs/PRODUCT_SPEC.md), [engine ↔ app API](docs/API.md), [permissions](docs/PERMISSIONS.md), [history](docs/HISTORY.md), [brand](docs/brand/BRAND.md). |

What comes next: [docs/ROADMAP.md](docs/ROADMAP.md). Changes: [CHANGELOG.md](CHANGELOG.md).

## Contributing

Kodama is a personal project and doesn't accept pull requests. Bug reports are welcome in
[Issues](https://github.com/rahul-connect/kodama/issues).

## Licence

[MIT](LICENSE) © 2026 Rahul Agarwal. Models and tools: see [Licences](#licences).

## About the author

Made by Rahul Agarwal. I build practical AI applications and I'm open to remote AI engineering work. Say hi on
LinkedIn.

[LinkedIn](https://www.linkedin.com/in/rahul-connect/) · [GitHub](https://github.com/rahul-connect)

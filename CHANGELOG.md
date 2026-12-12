# Changelog

All notable changes to Kodama. Versions follow [Semantic Versioning](https://semver.org). The release workflow
publishes the section of each tag (`v1.0.0` → `## [1.0.0]`) as the GitHub Release notes.

## [1.0.8] - 2026-12-12

### Changed
- **Wrong voice → a character now re-dubs the line in that character's voice.** The voice comes from that
  character's clearest lines in this video (lines you fixed or named yourself first), else their saved voice. The fix
  says "Re-dub in <name>'s voice", the panel closes with "Added to Fixes" and the line gets the blue pencil. Fixes
  waiting from earlier versions as "Wrong voice → <name>" become re-dubs too. Renaming a character still only changes
  the name. (Lines re-dubbed this way are made again on the next GPU run.)
- **No suggestion banners above the lines.** A line the AI thinks was shortened too much is a normal "Possible
  problem" line: its Fix menu shows the proposed line and "Re-dub with new text". "AI suggests checking (n)" is always
  in the line filter, also with the AI hints in the list turned off. "Improve n lines with …" and "Re-voice with
  original voices" are in the new "⋯" menu next to the filter, with their line count; both show the GPU time first.
- Voice warnings no longer name a character: "doesn't sound like the original speaker" (the check compares the dub
  with the line's own original audio).
- Name-only changes are saved at once; the Fixes tab says "2 name changes, no re-dub needed" apart from the lines to
  re-dub.

### Fixed
- **The Fixes tab no longer says "No fixes yet" while fixes wait;** a fix shows and goes at once. Its empty text no
  longer mentions dragging the seek bar.
- **Dark: opening a menu no longer turns the whole window navy** until it closes. Menus, popups and dialogs leave
  the background as it is (macOS's see-through grey window and sidebar, navy cards and selection).
- Dark: the "Search lines" placeholder is easier to read.

## [1.0.7] - 2026-12-12

### Fixed
- **Dark appearance no longer blanks the window.** Choosing Dark in Settings → General left only the dark window
  background, with nothing clickable, also after a restart. On a Mac where this happened, Kodama 1.0.7 opens normally;
  if it doesn't, it falls back to Light by itself (see below).
- **A bad setting can't lock you out:** if the window fails to draw while Kodama starts, it switches to the Light
  appearance and shows what went wrong at the top of the window. A part of the window that fails to draw shows its
  error instead of an empty area.
- Watch & review's player controls no longer overflow beside the sidebar with long audio or subtitle track names.
- Quitting no longer logs an error from the app delegate.

## [1.0.6] - 2026-12-12

### Fixed
- **A noisy line no longer keeps a wrong voice unnoticed.** A line whose own audio is covered by music or crowd
  noise, and that no other line sounds like, is voiced from its own clip; its dub must now match that clip as
  closely as two lines of one voice do, else it is made again and then marked "Possible problem", so you can fix it.
- **No voice choices by character name left:** the "minor characters … matching voices" line, its Change…, and the
  dialog with other characters' voices are gone. A wrong voice is fixed on its line with Fix.
- **Watch & review title:** one line over the whole width, "…" only when it doesn't fit, the full title on hover.
- Episodes of a saved voice are named by their clean title, not the file name.

## [1.0.5] - 2026-12-12

Voices no longer follow speaker names, so a wrong name can't give a line another character's voice.

### Changed
- **Each line is voiced from its own original audio** when it has at least ~1.5 s of clean speech. Shorter or noisy
  lines use nearby lines of the same scene that sound like them, then a saved voice that really sounds like them,
  and otherwise their own clip. A voice is never picked by a name.
- **Each dub is checked against the line's own original voice.** If it doesn't sound like it, the line is made again
  with its own clip as the voice (within the usual retake limit); if it still doesn't, it gets "Possible problem".
- **Names are labels:** a speaker Kodama isn't sure about shows as "Voice 1", "Voice 2"… Renaming a line or choosing
  another character in Fix changes only the label and re-dubs nothing; "Re-dub in <name>'s voice" still picks a voice
  when you ask for it.
- **"Re-voice with original voices"** in Watch & review for dubs made before this version: it shows the GPU time first
  and makes again only the lines whose voice changes.
- **"Show character names"** in the Watch & review list menu and in Settings → General → Review: one setting for
  every video (on by default). Off hides the name column; Fix and Ask Kodama still work.

## [1.0.4] - 2026-12-12

The best-model question no longer holds a dub up.

### Changed
- **"Ask me, then continue after 5 minutes"** is the new default for "When the best model isn't available". The
  question, the Library banner and the video's card count down: "Continuing with GPT-OSS 120B on Groq in 4:32 ·
  Choose…". If nobody answers, the dub continues with the next model in your list. Those lines are marked, and
  "Improve n lines" is offered later, once the best model is back. If the best model comes back first, the dub
  continues with it.
- "Wait" and "Continue" stay as answers and as settings. Settings → AI services sets how long Kodama waits for
  your answer (1, 5 or 15 minutes).

## [1.0.3] - 2026-12-12

A clearer setup wizard.

### Changed
- **GPU usage numbers only once an account is connected**, and only Kodama's own use: "Kodama used ~1.4 units this
  month" (Colab), "Kodama used ~3 of 30 hours this week" (Kaggle). Pick your Colab plan (Free / Pro: 100 /
  Pro+: 500 units a month) in the wizard or Settings; with Free there is no monthly total.
- **"How to dub" works like Settings → AI services:** a tick per way of making voices and arrows to change the
  order ("Kodama uses these in order. If one can't run, it tries the next."). Colab is ticked by default; Kaggle is
  ticked once you add its token.
- "Manual" is now **"Colab in your browser (manual)"**: you open Kodama's notebook in Colab yourself and bring the
  results back, for when automatic Colab doesn't work.
- **"This computer" is always listed:** on a capable computer it says the voice models (~size) are downloaded
  automatically after you approve; on others it is greyed out with the reason (e.g. "needs 16 GB of memory").
- **After "Skip for now"** the Library says what is missing ("Finish setup to start dubbing: a language model key /
  a GPU account") with a **Finish setup** button that opens the wizard at that step. Dub stays visible but is off,
  with the reason; "Only English subtitles" works once a language-model key is added. Adding videos, existing
  dubs, Watch & review and Settings all work. The banner goes away as soon as setup is complete.

## [1.0.2] - 2026-12-12

Install from Terminal, and build from source in one command.

### Added
- **Terminal install for Mac:**
  `curl -fsSL https://raw.githubusercontent.com/rahul-connect/kodama/main/scripts/install.sh | bash`
  downloads the latest DMG from GitHub Releases, checks its SHA-256, installs Kodama into /Applications (replacing
  an older copy, quitting a running one first), removes the quarantine attribute and opens it. Safe to run again;
  sudo only when /Applications needs it. README and website show it under the first-open note.
- Each release publishes `Kodama-SHA256.txt` (SHA-256 of the DMG and the Windows zip).

### Changed
- **Build from source:** `bash app/tool/install_dev_app.sh` first checks Xcode and its command line tools,
  CocoaPods, Flutter and uv (each missing one named with how to install it; `--check` only checks), makes the local
  signing certificate once if it is missing (else signs ad hoc), and installs into /Applications. The README lists
  the exact commands and prerequisites.
- CI runs shellcheck on the install and build scripts.

## [1.0.1] - 2026-12-12

Fixes for the first install and for uninstalling.

### Fixed
- **The tools install no longer fails at ffmpeg with "HTTP Error 403: Forbidden".** The download host refused
  Python's default user agent. ffmpeg now comes from GitHub release assets (pinned version, SHA-256 checked, with a
  second source as a fallback), every download says who it is (`Kodama/1.0`) and is tried 3 times with a pause.
  A failing source shows a plain message ("Couldn't download ffmpeg (the server refused). Kodama will try another
  source.") with the technical reason behind **Details**.
- A working ffmpeg already on the computer (e.g. Homebrew's) is used instead of a download.
- Each ffmpeg build is checked for the encoders Kodama needs before it is used.
- The other runtime downloads (the voice-detection model, the voice tools for "This computer") now also send a user
  agent and retry.
- Links (About → Made by, the repository) open with the system's `open` by its full path in the release app.

### Changed
- **Uninstall also removes the app:** after removing its data, keys and GPU copies, Kodama quits, a small helper
  moves Kodama.app to the Bin (wherever it is installed) and a notification says "Kodama is uninstalled". Your
  dubbed videos stay.
- The DMG window shows "Drag Kodama to Applications" and how to open Kodama the first time.
- README and website: a short first-open note right under the download buttons (Mac: Open Anyway in Privacy &
  Security; Windows: SmartScreen More info → Run anyway).
- Dev installs (`app/tool/install_dev_app.sh`) replace Kodama where it is already installed (/Applications by
  default), so there are never two copies.
- CI runs the packaged app's full tools install on a clean macos-15 runner (no Homebrew ffmpeg) and checks every
  ffmpeg source, so a download that starts failing is caught before a release.

## [1.0.0] - 2026-12-11

The first public version of Kodama, emotion-aware video dubbing: a desktop app that turns a video into an English
dub that keeps each character's voice and emotion.

### Dubbing
- Any video with a spoken language Whisper understands: with subtitles, or transcribed and translated by Kodama.
- Each character speaks in a voice cloned from their own lines (IndexTTS2), with the emotion of the original line.
- An English script written to fit each line's timing, keeping names, questions and meaning.
- Every line is checked (Whisper) and bad takes are retried; the music and effects of the original are kept.
- The dub is a new MKV: English audio and subtitles first, the original tracks kept, chapters kept.
- Series memory: character voices, name spellings, pronunciations and translation style carry over between episodes.

### Where the work runs
- Voices on a GPU in your own account: Google Colab (automatic), Kaggle (automatic) or by hand with the notebook;
  experimental on a capable NVIDIA PC or an Apple silicon Mac with 16 GB.
- The script by the language model you choose, with your own key: Gemini, Groq, OpenAI, Anthropic, OpenRouter or a
  local server (Ollama, LM Studio).
- Estimates before every dub; free limits are respected, and a dub that hits one waits and continues by itself.

### The app
- Library: drop videos in, per-video clip and Dub / subtitles-only choices, a queue with live progress.
- Watch & review: the player, every line with its original and dub, a Fix menu for each line, Ask Kodama in your
  own words; only the fixed lines are re-dubbed.
- Long videos in parts; pause, quit and restart without losing work; keeps running from the menu bar.
- Light and dark appearance; plain-language errors with what to do; self-repair; a complete uninstaller.
- macOS (Apple silicon and Intel); an early Windows build.

### Privacy
- No Kodama server, account or tracking. Audio is processed only in your own GPU account or on your computer; only
  text goes to the language model you chose. Keys stay in the system key store.

### Licences
- Kodama's code is MIT. Dubs are for personal, non-commercial use because of the voice models' licences
  (see `docs/ACKNOWLEDGEMENTS.md`).

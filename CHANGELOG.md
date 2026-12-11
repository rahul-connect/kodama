# Changelog

All notable changes to Kodama. Versions follow [Semantic Versioning](https://semver.org). The release workflow
publishes the section of each tag (`v1.0.0` → `## [1.0.0]`) as the GitHub Release notes.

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

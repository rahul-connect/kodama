# Kodama roadmap (after v1)

What is planned after v1, in order where the order matters. The product spec (`PRODUCT_SPEC.md`) stays the source
for what is built; this file is what comes next. Each item gets its own milestone session when it starts.

**Feature freeze (2026-12-11).** v1 is feature-complete with the "Final v1 fixes". From now on a new idea goes into
this file (the right section below, or "New ideas since the freeze"), it is not built. Fixes to what v1 already does
are still fine.

## v2, in order

1. **Series setup agent.** When the first episode of a new series is added: find the characters, their name
   spellings and pronunciations and the translation style in one guided pass, so the first dub already sounds right.
2. **Quality agent.** After a dub, finds clearly bad lines (cut off, wrong voice, wrong words, flat delivery) and
   fixes them by itself within a GPU budget the user sets; anything uncertain is listed for the user instead.
3. **Auto-update.** The app updates itself (signed builds; the runtime follows its version stamp).
4. **Watch while dubbing.** Start watching as soon as the first part is dubbed; later parts appear as they finish.

## Studio mode (opt-in)

Settings → Advanced → "Studio mode" adds a **Studio** sidebar item for people who want full control:

- **Cast:** the characters per series, voice clips to play, choose or lock the voice reference, rename / merge,
  name pronunciations, the translation style.
- **Script editor:** all lines as a table, search / replace, edit many lines at once, SRT export / import.
- **Quality report** per character (voice match, timing, words heard).
- **Job details and logs.**

## Watch & review additions not built yet

- Subtitle size and position.
- Resume where you left off.

## Kodama's own Google sign-in

Kodama's own OAuth client with `drive.file` only, instead of borrowing the Colab CLI's sign-in. Enables the Colab
Drive environment cache ("Speed up GPU setup" on Colab, see `PRODUCT_SPEC.md` §8).

## After that

- Skip intro / outro / recap (audio fingerprint).
- Keep the source's "signs" subtitle track as "English (signs)".
- Night mode (loudness).
- On-screen text translation overlays (OCR).
- Quality experiments: pyannote diarization, WhisperX, Bandit v2 — keep each only if it is measurably better.
- Face thumbnails in Fix (also to help speaker recognition).
- Anime4K toggle in the player.

## New ideas since the freeze

- Fix several lines at once from the seek bar again (the range drag was removed in v1 for being too easy to trigger
  by accident); if it comes back, a modifier key (Shift-drag) rather than a plain drag.
- Show "GPU setup counted once" next to the add-videos total when several videos share one Colab session (the
  engine already sends `setup_shared_minutes`).
- "Rename character" for a single episode only (v1 renames for the whole series).
- Name the language model that answered an Ask Kodama request in the answer, and let the user pick one for the next
  request.

## Known weak spots

- Speaker recognition on shouted lines.
- Kaggle environment cache not measured.
- Windows untested on real hardware.
- Upload speed to Colab ~0.25 MB/s.

## Dropped (don't build)

Export for TVs, volume balance, season batch, dual subtitles, standard English voice, share series setup, offline
upscaling, automatic content filters, interactive website demo.

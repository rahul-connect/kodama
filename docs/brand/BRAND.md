# Kodama — brand

**Name:** Kodama  
**Descriptor:** Emotion-aware video dubbing  
**Tagline:** Different language. Same emotion.  
**GitHub description:** Kodama — Emotion-aware AI dubbing for your videos. Keeps each character's voice, emotion and timing, with synced subtitles and line-by-line fixes. macOS app (Flutter + Python).  
**GitHub topics:** ai-dubbing, voice-cloning, text-to-speech, subtitles, anime, flutter, macos

Where each one goes:
- **Descriptor** (what it is): under the name in the README, on the About screen.
- **Tagline** (why it matters): near the logo, at the end of "Why Kodama", on the setup wizard's first screen.

README header:

```
[logo: kodama-mark.svg]
Kodama
Emotion-aware video dubbing
Different language. Same emotion.
```

## Why Kodama?
In Japanese, *kodama* (木霊) means both an echo and a spirit believed to live in trees. In folklore, a voice echoing through the mountains was sometimes said to be a tree spirit answering back.

Inspired by this, Kodama re-creates a video's dialogue in English while aiming to preserve each character's voice, emotion and timing. It began as a way to enjoy anime beyond the language barrier, and works with videos from anywhere.

*Different language. Same emotion.*

## Responsible use (README section)
Kodama uses voice cloning to imitate the voices in a video. Please use it responsibly:
- Use it for personal viewing of videos you have the right to watch.
- Don't publish or share dubbed copies.
- Don't use cloned voices to impersonate anyone.
AI-generated speech is an imitation, not the original actors' performance.

## Icon — "Call and answer"
Two arcs facing each other: the original voice (solid) and its echo (lighter). Together they form a leaf, a nod to the tree spirit without drawing one. Original geometry; must never resemble Studio Ghibli's kodama figures.

| File | Use |
|---|---|
| kodama-icon.svg | Master app icon (macOS .icns / Windows .ico source, 1024 px) |
| kodama-icon-small.svg | 16–32 px sizes (thicker strokes, stronger echo) |
| kodama-mark.svg | Mark without background (README header, About screen, in-app) |
| kodama-icon-light.svg | Light variant (paper background, ink echo) for light contexts only; the app icon itself stays dark |

## Colours
| Token | Hex | Use |
|---|---|---|
| Ink | #141A28 | Icon background, dark surfaces |
| Vermilion | #E5482D | Mark, primary accent |
| Vermilion echo | #E5482D at 45 % | Echo arc |
| Paper | #F3ECE2 | Light backgrounds |

### Dark theme (the design since v1.0.8)
- **Window and sidebar:** macOS's own see-through grey (the native vibrancy), never painted over.
- **Cards, dialogs, tooltips and the opened line:** navy (Card / Sidebar tokens below); the selected line's highlight
  is navy too.
- **Menus, popups and dialogs never change the background behind them.** While one is open macos_ui stops the
  see-through and paints the theme's canvas colour instead; in Dark that is the macOS dark window grey `#282828`
  (`Brand.darkWindow`), so nothing visible changes. It must never be navy (the whole window turned navy in v1.0.7).
- Text fields (and "Search lines") use the field tokens: Sidebar fill, Border, placeholder `#8C93A3` (WCAG AA).

### Dark theme tokens (app: `Brand` in `app/lib/core/ui/brand.dart`)
| Token | Hex | Use |
|---|---|---|
| Window | #282828 | What shows behind content while a menu / popup / dialog is open (the see-through grey otherwise) |
| Canvas | #141A28 (Ink) | Navy surfaces drawn by Kodama itself |
| Sidebar | #0E1320 | Sidebar, a little darker |
| Card | #1E2537 | Cards, dialogs, tooltips, a little lighter |
| Border | #2F3850 | Thin borders and dividers, lighter again |
| Text | #F3ECE2 (Paper) | Text |
| Secondary | #A9B0BF | Secondary text, grey icons |
| Working (blue) | #82BCFF | Dubbing / Waiting badges, selections |
| Warning (orange) | #FFB45C | Warnings |
| Error (red) | #FF8D85 | Failed, errors |
| Engine (green) | #6AD997 | The engine's running dot only |

Every text / status token passes WCAG AA (4.5 : 1) on the window grey, canvas, sidebar and cards. Primary buttons invert (paper fill,
ink text); outline buttons get light borders. Vermilion stays brand only. The video player area stays black. The mark
on dark is the master icon's (vermilion echo; the small icon's stronger echo at 32 px and below). The light theme uses
the system colours as before.

## Feature names
- **Fix** — the fix flow (timeline quick fixes, Describe a problem, Apply fixes). Icon: a pencil.
- **Ask Kodama** — asking the assistant about the video and the dub. Icon: the Kodama two-arc mark (reserved for
  this; no sparkle icons anywhere).
Everything else uses plain names (Library, Settings, Watch & review). The series voice library works automatically in the background and has no screen of its own.

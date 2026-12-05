# Kodama (AI Dub Studio)

Dubs your own videos into English with AI voices that keep each character's voice and
emotion. Monorepo:

| Folder | What |
|---|---|
| `engine/` | Python engine (package `dubpoc`): prepare, assemble, remix, evaluate, speakers + the GPU worker (`engine/colab/`). Docs: [engine/README.md](engine/README.md) |
| `app/` | Flutter desktop app, Kodama (macOS; Windows experimental). Docs: [app/CLAUDE.md](app/CLAUDE.md) |
| `docs/` | [Product spec](docs/PRODUCT_SPEC.md), [engine ↔ app API](docs/API.md), [PoC spec](docs/POC_SPEC.md) |
| `input/ work/ output/ glossary/ settings/` | your data (not in git) |

```bash
uv run prepare --full          # all engine commands run from this folder
uv run pytest                  # regression test (no GPU, no network for the LLM)
```

See [CLAUDE.md](CLAUDE.md) for how the parts fit together.

## Install and uninstall (the app, Kodama)

- **Mac:** open `Kodama-mac.dmg` and drag Kodama to Applications (first open: right-click → Open).
  **To uninstall, use Kodama → Settings → Advanced → "Uninstall Kodama…" before dragging it to the Trash**: it lists
  and removes its tools, data, Keychain items and the copies it stored in your GPU accounts (dubbed videos stay).
  Dragging the app to the Trash alone leaves those behind.
- **Windows:** `Kodama-Setup-windows.exe`; uninstall from Settings → Apps (the uninstaller removes the same things).
- What Kodama asks permission for, and why: [docs/PERMISSIONS.md](docs/PERMISSIONS.md).

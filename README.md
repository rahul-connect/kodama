# AI Dub Studio

Dubs your own videos into English with AI voices that keep each character's voice and
emotion. Monorepo:

| Folder | What |
|---|---|
| `engine/` | Python engine (package `dubpoc`): prepare, assemble, remix, evaluate, speakers + the GPU worker (`engine/colab/`). Docs: [engine/README.md](engine/README.md) |
| `app/` | Flutter desktop app (placeholder until M4) |
| `docs/` | [Product spec](docs/PRODUCT_SPEC.md), [engine ↔ app API](docs/API.md), [PoC spec](docs/POC_SPEC.md) |
| `input/ work/ output/ glossary/ settings/` | your data (not in git) |

```bash
uv run prepare --full          # all engine commands run from this folder
uv run pytest                  # regression test (no GPU, no network for the LLM)
```

See [CLAUDE.md](CLAUDE.md) for how the parts fit together.

"""Where the engine's code and the user's data live.

ENGINE_ROOT  engine/ (this package's project folder)
COLAB_DIR    engine/colab/: the GPU worker files copied into every job zip
DATA_ROOT    the folder holding input/, work/, output/, glossary/, settings/ and .env:
             the repository root by default, or $KODAMA_DATA_ROOT (used by the tests)
"""

from __future__ import annotations

import os
from pathlib import Path

ENGINE_ROOT = Path(__file__).resolve().parents[2]
COLAB_DIR = ENGINE_ROOT / "colab"
DATA_ROOT = Path(os.environ["KODAMA_DATA_ROOT"]).resolve() if os.environ.get("KODAMA_DATA_ROOT") else ENGINE_ROOT.parent

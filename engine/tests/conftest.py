import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))


@pytest.fixture
def home(tmp_path, monkeypatch):
    """A private app-data folder (job store, usage meter, limits.json) for one test."""
    d = tmp_path / "appdata"
    monkeypatch.setenv("AIDUB_HOME", str(d))
    return d


@pytest.fixture(autouse=True)
def no_remote_gpu(monkeypatch):
    """No test may reach a real Colab / Kaggle account (also not through `job` subprocesses)."""
    monkeypatch.setenv("AIDUB_NO_REMOTE_TOOLS", "1")

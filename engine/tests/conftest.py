import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))


@pytest.fixture(scope="session", autouse=True)
def session_home(tmp_path_factory):
    """Module / session fixtures (e.g. test_pipeline's prepare run) run before `home`: they get a temporary
    app-data folder of their own, never the user's real one."""
    mp = pytest.MonkeyPatch()
    mp.setenv("KODAMA_HOME", str(tmp_path_factory.mktemp("appdata-session")))
    mp.setenv("DUBPOC_TESTING", "1")
    yield
    mp.undo()


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    """A private app-data folder (job store, usage meter, limits.json) for EVERY test (autouse: a test that forgets
    it must never reach the user's real Library). DUBPOC_TESTING makes `appdata.app_dir` refuse the real folder
    also in step subprocesses, where PYTEST_CURRENT_TEST is not always set."""
    d = tmp_path / "appdata"
    monkeypatch.setenv("KODAMA_HOME", str(d))
    monkeypatch.setenv("DUBPOC_TESTING", "1")
    return d


def _real_app_data() -> list[Path]:
    """The user's real app-data folders (checked, never written)."""
    from dubpoc.core import appdata

    base = appdata._base()
    return [base / n for n in (appdata.APP, *appdata.OLD_APPS)]


def _stamp() -> dict[str, tuple[int, int]]:
    out = {}
    for d in _real_app_data():
        for f in ("jobs.db", "jobs.db-wal", "limits.json", "llm_quota.json", "timings.json", "gpu_settings.json",
                  "lifecycle.json"):
            p = d / f
            if p.exists():
                st = p.stat()
                out[str(p)] = (st.st_mtime_ns, st.st_size)
    # the user's data at the repo root (a file added or removed changes its folder's time)
    root = Path(__file__).resolve().parents[2]
    for d in ("output", "work", "work/clips", "work/cache", "glossary", "settings"):
        p = root / d
        if p.is_dir():
            out[str(p)] = (p.stat().st_mtime_ns, 0)
    return out


_BEFORE: dict[str, tuple[int, int]] = {}


def pytest_sessionstart(session):
    _BEFORE.update(_stamp())


def pytest_sessionfinish(session, exitstatus):
    """Fail the run when anything in the real app-data folder changed while the tests ran."""
    changed = sorted(k for k, v in _stamp().items() if _BEFORE.get(k) != v)
    if changed:
        session.exitstatus = 1
        print("\nERROR: tests changed the real app-data folder: " + ", ".join(changed), file=sys.stderr)


@pytest.fixture(autouse=True)
def no_remote_gpu(monkeypatch):
    """No test may reach a real Colab / Kaggle account (also not through `job` subprocesses)."""
    monkeypatch.setenv("KODAMA_NO_REMOTE_TOOLS", "1")


class FakeAwake:
    def __init__(self):
        self.held = False

    def hold(self):
        self.held = True

    def release(self):
        self.held = False


@pytest.fixture(autouse=True)
def calm_computer(monkeypatch):
    """M8c probes: online, plenty of disk, no battery, no real keep-awake (tests change them as needed)."""
    from dubpoc.core import lifecycle

    monkeypatch.setattr(lifecycle, "ONLINE", lambda: True)
    monkeypatch.setattr(lifecycle, "DISK_FREE", lambda p: int(500e9))
    monkeypatch.setattr(lifecycle, "BATTERY", lambda: None)
    monkeypatch.setattr(lifecycle, "AWAKE", FakeAwake)
    lifecycle.forget_online()

"""Tests never touch the user's real data (the M8b leak: tests created jobs in the real Library)."""
import os
import subprocess
import sys

import pytest

from kodama_engine.core import appdata
from kodama_engine.core.store import Store


def test_every_test_has_its_own_app_data_folder(home, tmp_path):
    assert appdata.app_dir() == home
    assert str(home).startswith(str(tmp_path))
    j = Store().create(str(tmp_path / "x.mkv"), {"full": True}, None, "manual", "x_full")
    assert Store().get(j.id).id == j.id
    assert (home / "jobs.db").exists()


def test_the_real_app_data_folder_is_refused_in_tests(monkeypatch):
    monkeypatch.delenv("KODAMA_HOME")
    with pytest.raises(appdata.RealDataInTest):
        appdata.app_dir()
    with pytest.raises(appdata.RealDataInTest):
        Store()


def test_step_subprocesses_refuse_it_too(monkeypatch):
    env = {k: v for k, v in os.environ.items() if k not in ("KODAMA_HOME", "PYTEST_CURRENT_TEST")}
    r = subprocess.run([sys.executable, "-c", "from kodama_engine.core import appdata; appdata.app_dir()"], env=env,
                       capture_output=True, text=True)
    assert r.returncode != 0 and "RealDataInTest" in r.stderr

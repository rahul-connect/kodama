"""jobs.db survives a crash or a power cut in the middle of a write (M8a).

WAL + synchronous=FULL on every connection (appdata.connect). A process killed inside a transaction leaves nothing
of it behind; a WAL file cut off at any byte (a write that never reached the disk) opens as a consistent database
holding exactly the commits that were complete.
"""

from __future__ import annotations

import os
import shutil
import signal
import sqlite3
import subprocess
import sys
import textwrap
import time

from kodama_engine.core.store import Store
from kodama_engine.core.usage import Meter


def _pragmas(db: sqlite3.Connection) -> tuple[str, int]:
    return db.execute("PRAGMA journal_mode").fetchone()[0], db.execute("PRAGMA synchronous").fetchone()[0]


def test_every_connection_is_wal_and_flushed(tmp_path):
    p = tmp_path / "jobs.db"
    st = Store(p)
    try:
        assert _pragmas(st.db) == ("wal", 2)  # 2 = FULL
        assert _pragmas(st._event_db()) == ("wal", 2)
        seen = []
        import threading

        t = threading.Thread(target=lambda: seen.append(_pragmas(st._event_db())))  # a job thread's own connection
        t.start()
        t.join()
        assert seen == [("wal", 2)]
        m = Meter(p)
        assert _pragmas(m.db) == ("wal", 2)
        m.close()
    finally:
        st.close()


def test_a_writer_killed_mid_transaction_leaves_nothing_half_written(tmp_path):
    p = tmp_path / "jobs.db"
    st = Store(p)
    done = st.create("/videos/kept.mkv")
    st.close()
    code = textwrap.dedent(f"""
        import sys, time
        from kodama_engine.core.store import Store
        st = Store({str(p)!r})
        st.db.execute("BEGIN IMMEDIATE")
        for i in range(500):
            st.db.execute("INSERT INTO jobs (id, file, options, state, gpu_provider, created_at, updated_at)"
                          " VALUES (?,?,?,?,?,?,?)", (f"j_half{{i}}", "/x.mkv", "{{}}", "queued", "manual", 0, 0))
        print("inside", flush=True)
        time.sleep(60)  # killed here, before COMMIT: the power goes out
    """)
    env = {**os.environ, "KODAMA_HOME": str(tmp_path)}
    proc = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, text=True, env=env)
    try:
        assert proc.stdout.readline().strip() == "inside"
    finally:
        proc.send_signal(signal.SIGKILL)
        proc.wait()
    st = Store(p)
    try:
        assert st.db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        assert [j.id for j in st.list()] == [done.id]  # the cut transaction is simply not there
        again = st.create("/videos/after.mkv")  # and the store keeps working
        assert {j.id for j in st.list()} == {done.id, again.id}
    finally:
        st.close()


def test_a_wal_cut_off_at_any_byte_opens_with_the_complete_commits(tmp_path):
    p = tmp_path / "jobs.db"
    st = Store(p, persist_events=False)
    st.db.execute("PRAGMA wal_autocheckpoint=0")  # keep every commit in the WAL, as between two checkpoints
    ids = []
    for i in range(12):
        ids.append(st.create(f"/videos/ep{i:02d}.mkv").id)
        time.sleep(0.001)
    wal = p.with_name("jobs.db-wal")
    size = wal.stat().st_size
    assert size > 0
    snap_db, snap_wal = p.read_bytes(), wal.read_bytes()  # the disk as it is, the writer still open
    st.close()
    counts = []
    for cut in sorted({0, 32, 1000, size // 7, size // 3, size // 2, (2 * size) // 3, size - 100, size - 1, size}):
        d = tmp_path / f"cut{cut}"
        d.mkdir()
        (d / "jobs.db").write_bytes(snap_db)
        (d / "jobs.db-wal").write_bytes(snap_wal[:cut])  # the rest of the write never reached the disk
        st2 = Store(d / "jobs.db", persist_events=False)
        try:
            assert st2.db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
            got = sorted(j.id for j in st2.list())
            n = len(got)
            created = sorted(ids, key=ids.index)[:n]
            assert got == sorted(created)  # exactly the first n commits, never a part of one
            for j in st2.list():
                assert j.file.startswith("/videos/ep") and j.state.value == "queued"
            counts.append(n)
        finally:
            st2.close()
        shutil.rmtree(d)
    assert counts == sorted(counts) and counts[-1] == 12 and counts[0] < 12

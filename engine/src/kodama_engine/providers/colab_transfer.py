"""Chunked file transfer to / from a Colab runtime (M8b fix). Runs with the Colab CLI's OWN Python
(`<colab tool env>/bin/python colab_transfer.py …`), so the runtime proxy token stays inside that process: it is
never printed, logged or put on a command line. Standalone on purpose: no kodama_engine imports.

The Colab CLI's own `upload` sends a whole file as one base64 PUT marked chunk 1 (and its parent folder must
exist), which breaks for larger files. This uses the Jupyter contents API's real chunk protocol:
PUT /api/contents/<path> {"type": "file", "format": "base64", "content": …, "chunk": k}, k = 1 for the first
chunk (the server creates / truncates the file), 2, 3, … for the next ones (appended) and -1 for the last one.
A one-chunk file is sent as chunk 1 alone (that already writes the whole file). Before each chunk the server's
size of the file is checked, so a retry never appends twice and a later Try again resumes where it stopped.

Downloads use GET /files/<path> with an HTTP Range per piece (resumable, nothing split on the runtime).

Usage:  python colab_transfer.py put <session> <local> <remote> [chunk_bytes]
        python colab_transfer.py get <session> <remote> <local> [chunk_bytes]
Prints one JSON line per step ({"sent": bytes, "of": size} / {"got": …}) and a last line {"ok": true, …} or
{"ok": false, "error": "<status / short reason, no address>"}.
"""
from __future__ import annotations

import base64
import json
import os
import sys
import time
from urllib.parse import quote

CHUNK = 8 * 1024 * 1024
TRIES = 4
WAITS = (3, 10, 30, 60)


def say(**kw) -> None:
    print(json.dumps(kw), flush=True)


def why(e: Exception) -> str:
    """The reason without the address (the URL holds the proxy token)."""
    r = getattr(e, "response", None)
    if r is not None:
        return f"HTTP {r.status_code} {r.reason or ''}".strip()
    return type(e).__name__


class Runtime:
    def __init__(self, session: str):
        from colab_cli.common import state  # the CLI's own session store (refreshes the token when near expiry)

        import requests

        self.requests = requests
        self.state, self.name = state, state.resolve_session(session)
        self._load()

    def _load(self) -> None:
        s = self.state.get_session(self.name)
        if s is None:
            raise RuntimeError("no such Colab session")
        self.base, self.token = s.url.rstrip("/"), s.token

    def _req(self, method: str, kind: str, path: str, timeout: float, **kw):
        url = f"{self.base}/{kind}/{quote(path.strip('/'), safe='/')}"
        params = {"authuser": "0", "colab-runtime-proxy-token": self.token, **kw.pop("params", {})}
        r = self.requests.request(method, url, params=params, timeout=timeout, **kw)
        if r.status_code in (401, 403):  # the proxy token ran out: load the session again (the CLI refreshes it)
            self._load()
            params["colab-runtime-proxy-token"] = self.token
            r = self.requests.request(method, url, params=params, timeout=timeout, **kw)
        return r

    def size(self, path: str) -> int | None:
        r = self._req("GET", "api/contents", path, 60, params={"content": "0"})
        if r.status_code == 404:
            return None
        r.raise_for_status()
        return int(r.json().get("size") or 0)

    def mkdirs(self, folder: str) -> None:
        parts = [p for p in folder.strip("/").split("/") if p]
        for i in range(1, len(parts) + 1):
            p = "/".join(parts[:i])
            if self.size(p) is None:
                r = self._req("PUT", "api/contents", p, 60, json={"type": "directory"})
                if r.status_code not in (200, 201, 409):
                    r.raise_for_status()

    def put_chunk(self, path: str, data: bytes, k: int) -> None:
        body = {"name": path.rsplit("/", 1)[-1], "path": path.strip("/"), "type": "file", "format": "base64",
                "content": base64.b64encode(data).decode("ascii"), "chunk": k}
        self._req("PUT", "api/contents", path, 300, json=body).raise_for_status()

    def get_range(self, path: str, start: int, end: int) -> bytes:
        r = self._req("GET", "files", path, 300, headers={"Range": f"bytes={start}-{end - 1}"})
        r.raise_for_status()
        if r.status_code == 200 and (start or len(r.content) > end - start):  # no Range support: cut it here
            return r.content[start:end]
        return r.content


def retry(step, what: str):
    last = None
    for i in range(TRIES):
        try:
            return step()
        except Exception as e:  # noqa: BLE001 - network, HTTP 5xx, timeouts: try again
            last = e
            say(retry=what, why=why(e), attempt=i + 1)
            time.sleep(WAITS[i])
    raise RuntimeError(f"{what}: {why(last)}")


def put(rt: Runtime, local: str, remote: str, chunk: int) -> dict:
    size = os.path.getsize(local)
    n = max(1, -(-size // chunk))
    if "/" in remote.strip("/"):
        rt.mkdirs(remote.strip("/").rsplit("/", 1)[0])
    with open(local, "rb") as f:
        k = 0
        while k < n:
            start = k * chunk
            have = retry(lambda: rt.size(remote), "checking the upload")
            if k and have != start:  # what is on the runtime does not end where this chunk starts
                if have and have % chunk == 0 and have < size:
                    k = have // chunk  # resume after the last whole chunk
                    continue
                k = 0  # anything else: start the file again (chunk 1 truncates it)
                continue
            if k == 0 and have and have % chunk == 0 and 0 < have < size and os.environ.get("RESUME", "1") == "1":
                k = have // chunk  # a Try again: the runtime still has the first chunks
                say(resume=have)
                continue
            f.seek(start)
            data = f.read(chunk)
            num = 1 if k == 0 else (-1 if k == n - 1 else k + 1)
            retry(lambda: rt.put_chunk(remote, data, num), f"chunk {k + 1} of {n}")
            k += 1
            say(sent=min(size, k * chunk), of=size)
    got = retry(lambda: rt.size(remote), "checking the upload")
    if got != size:
        raise RuntimeError(f"the runtime has {got} of {size} bytes")
    return {"ok": True, "size": size, "chunks": n}


def get(rt: Runtime, remote: str, local: str, chunk: int) -> dict:
    size = retry(lambda: rt.size(remote), "checking the download")
    if size is None:
        return {"ok": False, "error": "not found", "missing": True}
    part = local + ".part"
    have = os.path.getsize(part) if os.path.exists(part) else 0
    have -= have % chunk  # resume after the last whole piece
    with open(part, "ab" if have else "wb") as o:
        o.truncate(have)
        o.seek(have)
        pos = have
        while pos < size:
            end = min(size, pos + chunk)
            data = retry(lambda: rt.get_range(remote, pos, end), f"bytes {pos}-{end}")
            if len(data) != end - pos:
                raise RuntimeError(f"got {len(data)} of {end - pos} bytes")
            o.write(data)
            pos = end
            say(got=pos, of=size)
    os.replace(part, local)
    return {"ok": True, "size": size}


def main(argv: list[str]) -> int:
    op, session, a, b = argv[1:5]
    chunk = int(argv[5]) if len(argv) > 5 else CHUNK
    try:
        rt = Runtime(session)
        res = put(rt, a, b, chunk) if op == "put" else get(rt, a, b, chunk)
    except Exception as e:  # noqa: BLE001
        res = {"ok": False, "error": str(e) if isinstance(e, RuntimeError) else why(e)}
    say(**res)
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))

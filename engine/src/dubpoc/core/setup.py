"""Setup helpers for the app's wizard and Settings (docs/API.md /v1/providers/...).

test(id)        does this provider work right now? A cheap, free call with the key or login it uses.
ColabSignIn     the Colab CLI's one-time Google login (console flow: it prints a URL, the user signs in
                in the browser and pastes back a code). Driven by the app; the code and tokens are
                never logged, and the CLI's own log is deleted after every call.
"""

from __future__ import annotations

import json
import re
import subprocess
import threading
import time
import urllib.error
import urllib.request

from ..providers import gpu as gpus
from ..providers.remote import env_value, scrub_colab_log, tail
from . import keys as appkeys

UA = {"User-Agent": "kodama-engine/1"}


def _http(url: str, headers: dict, timeout: float = 15) -> tuple[int, str]:
    req = urllib.request.Request(url, headers={**UA, **headers})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 - fixed https URLs only
            return r.status, ""
    except urllib.error.HTTPError as e:
        try:
            body = json.loads(e.read().decode(errors="replace"))
            msg = (body.get("error") or {}).get("message") if isinstance(body.get("error"), dict) else body.get("error")
        except Exception:  # noqa: BLE001
            msg = ""
        return e.code, str(msg or e.reason)[:200]
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        return 0, str(getattr(e, "reason", e))[:200]


def _ok(pid: str, message: str, **extra) -> dict:
    return {"id": pid, "ok": True, "message": message, "action": None, **extra}


def _bad(pid: str, code: str, message: str, action: str, **extra) -> dict:
    return {"id": pid, "ok": False, "code": code, "message": message, "action": action, **extra}


def test(pid: str) -> dict:
    src = appkeys.status()
    if pid in ("gemini", "groq"):
        env = appkeys.NAMES[pid]
        key = env_value(env)
        name = "Gemini" if pid == "gemini" else "Groq"
        site = "aistudio.google.com" if pid == "gemini" else "console.groq.com"
        if not key:
            return _bad(pid, "key_missing", f"No {name} API key.", f"Get a free key at {site} and add it here.",
                        source=None)
        if pid == "gemini":
            code, msg = _http("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1", {"x-goog-api-key": key})
        else:
            code, msg = _http("https://api.groq.com/openai/v1/models", {"Authorization": f"Bearer {key}"})
        if code == 200:
            return _ok(pid, f"{name} accepted the key.", source=src.get(pid))
        if code in (400, 401, 403):
            return _bad(pid, "key_rejected", f"{name} refused the key{': ' + msg if msg else ''}.",
                        f"Check the key (copy it again from {site}).", source=src.get(pid))
        return _bad(pid, "unreachable", f"Could not reach {name} ({msg or code}).",
                    "Check the internet connection and try again.", source=src.get(pid))
    from .. import llm_providers as lp  # noqa: PLC0415

    if pid in lp.KINDS:
        return {**lp.test(pid), "source": src.get(pid)}
    pid = gpus.ALIASES.get(pid, pid)
    if pid not in gpus.PROVIDERS:
        return _bad(pid, "unknown_provider", f"There is no provider called {pid!r}.", "Use gemini, groq or a GPU provider.")
    prov = gpus.get(pid)
    st = prov.status()
    if st["status"] == "not_implemented":
        return _bad(pid, "provider_not_implemented", f"{prov.label} is not available yet.", "Choose Colab, Kaggle or Manual.")
    if pid == "manual":
        return _ok(pid, "Always available: you run the notebook yourself.")
    try:
        prov.check()
    except gpus.GPUProviderError as e:
        return _bad(pid, e.err.code, e.err.message, e.err.action, source=src.get("kaggle") if pid == "kaggle" else None)
    if pid == "colab":
        code, out = prov.colab("sessions", timeout=60)
        if code == 0 and "authoriz" not in out.lower():
            return _ok(pid, "Signed in to Colab.")
        e = prov.err(out, "checking the login")
        return _bad(pid, e.code, e.message, "Sign in to Colab (button above).")
    if pid == "kaggle":
        code, out = prov.kg("kernels", "list", "--mine", "--page-size", "1", timeout=60)
        if code == 0:
            return _ok(pid, "Kaggle accepted the token.", source=src.get("kaggle"))
        e = prov.err(out, "checking the token")
        return _bad(pid, e.code, e.message, e.action, source=src.get("kaggle"))
    return _ok(pid, st.get("message") or "Ready.")


URL_RE = re.compile(r"https://accounts\.google\.com/\S+")


class ColabSignIn:
    """One sign-in at a time. state: idle | needs_code | signed_in | failed."""

    def __init__(self):
        self.proc: subprocess.Popen | None = None
        self.out: list[str] = []
        self.url: str | None = None
        self.lock = threading.Lock()

    def _reader(self, p: subprocess.Popen) -> None:
        for line in p.stdout:  # type: ignore[union-attr]
            self.out.append(line)
            if not self.url and (m := URL_RE.search(line)):
                self.url = m[0]

    def begin(self) -> dict:
        with self.lock:
            if self.proc and self.proc.poll() is None and self.url:
                return {"state": "needs_code", "url": self.url}
            t = test("colab")
            if t["ok"]:
                return {"state": "signed_in", "message": t["message"]}
            if t.get("code", "").endswith("_cli_missing"):
                return {"state": "failed", "message": t["message"], "action": t["action"]}
            prov = gpus.get("colab")
            self.out, self.url = [], None
            self.proc = subprocess.Popen([prov.exe(), "sessions"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=subprocess.STDOUT, text=True, bufsize=1)
            threading.Thread(target=self._reader, args=(self.proc,), daemon=True).start()
            end = time.time() + 30
            while time.time() < end and not self.url and self.proc.poll() is None:
                time.sleep(0.1)
            if self.url:
                return {"state": "needs_code", "url": self.url}
            code = self.proc.poll()
            scrub_colab_log()
            if code == 0:
                return {"state": "signed_in", "message": "Signed in to Colab."}
            self._kill()
            return {"state": "failed", "message": f"The Colab sign-in did not start: {tail(''.join(self.out))}",
                    "action": "Try again; if it repeats, check the internet connection."}

    def finish(self, code: str) -> dict:
        with self.lock:
            p = self.proc
            if not p or p.poll() is not None or not self.url:
                return {"state": "failed", "message": "No Colab sign-in is waiting for a code.", "action": "Start the sign-in again."}
            try:
                p.stdin.write(code.strip() + "\n")  # type: ignore[union-attr]
                p.stdin.flush()  # type: ignore[union-attr]
                rc = p.wait(90)
            except (OSError, subprocess.TimeoutExpired):
                rc = None
            finally:
                scrub_colab_log()
            if rc == 0:
                self.proc = None
                return {"state": "signed_in", "message": "Signed in to Colab."}
            self._kill()
            return {"state": "failed", "message": "Colab did not accept the code.",
                    "action": "Start the sign-in again and paste the newest code (it works only once)."}

    def _kill(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.kill()
        self.proc, self.url = None, None


COLAB_SIGNIN = ColabSignIn()

"""Who is signed in to the Colab tool, and signing out (Settings → Colab).

The Colab CLI has no "whoami" or "logout". Its Google token is in the OS keyring (service
"google-colab-cli"). A short helper runs in the CLI's own Python (the uv tool environment, which has
`keyring` and `google-auth`), so the token never leaves that process: it prints only the account email,
or deletes the keyring item. Nothing here logs the token. `$KODAMA_COLAB_PYTHON` overrides the
interpreter (tests point it at a fake)."""

from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path

from ..providers import gpu as gpus

SERVICE, USER = "google-colab-cli", "oauth_token"
LEGACY = Path.home() / ".config" / "colab-cli" / "token.json"

WHOAMI = r'''
import json, sys
try:
    import keyring
    tok = keyring.get_password("google-colab-cli", "oauth_token")
except Exception:
    tok = None
if not tok:
    print(json.dumps({"signed_in": False})); sys.exit(0)
try:
    from google.oauth2.credentials import Credentials
    from google.auth.transport.requests import AuthorizedSession, Request
    info = json.loads(tok)
    creds = Credentials.from_authorized_user_info(info)
    if not creds.valid:
        creds.refresh(Request())
    r = AuthorizedSession(creds).get("https://www.googleapis.com/oauth2/v2/userinfo", timeout=15)
    email = r.json().get("email") if r.ok else None
    print(json.dumps({"signed_in": True, "account": email}))
except Exception as e:
    print(json.dumps({"signed_in": True, "account": None, "error": type(e).__name__}))
'''

SIGNOUT = r'''
import json, keyring
try:
    keyring.delete_password("google-colab-cli", "oauth_token")
except Exception:
    pass
print(json.dumps({"signed_in": False}))
'''

_cache: tuple[float, dict] | None = None


def _python() -> str | None:
    if p := os.environ.get("KODAMA_COLAB_PYTHON"):
        return p
    if os.environ.get("KODAMA_NO_REMOTE_TOOLS"):  # tests: never the real keyring
        return None
    try:
        exe = Path(gpus.get("colab").exe()).resolve()  # ~/.local/bin/colab -> <tool env>/bin/colab
    except Exception:  # noqa: BLE001 - the CLI is not installed
        return None
    py = exe.parent / "python"
    return str(py) if py.exists() else None


def _run(code: str) -> dict | None:
    py = _python()
    if not py:
        return None
    try:
        r = subprocess.run([py, "-c", code], capture_output=True, text=True, timeout=40)
        return json.loads(r.stdout.strip().splitlines()[-1])
    except (OSError, subprocess.TimeoutExpired, ValueError, IndexError):
        return None


def account(max_age: float = 300) -> dict:
    """{"signed_in": bool, "account": email or None}; cached for a few minutes (it asks Google)."""
    global _cache
    if _cache and time.time() - _cache[0] < max_age:
        return _cache[1]
    r = _run(WHOAMI) or {"signed_in": False, "account": None, "error": "cli_missing"}
    r = {"signed_in": bool(r.get("signed_in")), "account": r.get("account")}
    _cache = (time.time(), r)
    return r


def forget() -> None:
    global _cache
    _cache = None


def sign_out() -> dict:
    """Remove this Mac's Colab login (the keyring token and an old plaintext token file)."""
    _run(SIGNOUT)
    try:
        LEGACY.unlink()
    except OSError:
        pass
    forget()
    return {"signed_in": False, "account": None}

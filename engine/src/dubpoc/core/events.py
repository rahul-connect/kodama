"""In-process event stream: progress, warnings, errors and state changes of jobs.

M3 sends these over WS /v1/events unchanged (docs/API.md). Subscribers are plain callables;
a subscriber that raises is dropped from that event, never the publisher. The last events
are kept so a late subscriber (or `job status`) can catch up.
"""

from __future__ import annotations

import re
import threading
import time
from collections import deque
from dataclasses import asdict, dataclass, field
from typing import Any, Callable


_CMD = [  # commands the CLI user types → what the app user does instead
    (re.compile(r"`uv run job start [^`]*`"), "Try again"),
    (re.compile(r"`uv run job resume [^`]*`"), "Resume"),
    (re.compile(r"`uv run engine serve[^`]*`"), "restart Kodama"),
]
_SEE_LOG = re.compile(r"\b[Ss]ee (?:the log )?(?:[~/]|[A-Za-z]:\\)[^,;\n]*?\.log\b")
_PATH = re.compile(r"""(?<![\w.])(?:~?/(?:[^\s/,;:'"`()]+(?: [^\s/,;:'"`()]+)*/)+|[A-Za-z]:\\(?:[^\s\\,;:'"`()]+(?: [^\s\\,;:'"`()]+)*\\)+)([^\s/\\,;:\'"`()]*)""")
_JOB_ID = re.compile(r"\b(?:[Jj]ob )?j_[0-9a-f]{6}(?:_p\d+)?\b")
_URL = re.compile(r"\b(?:https?|wss?|file):/{1,3}[^\s'\"`<>)]*", re.I)
_FLAG = re.compile(r"`[^`]*(?:--|\s-[a-zA-Z]\b)[^`]*`|(?<![\w-])--[a-z][\w-]*(?:[ =](?!-)[\w.:-]+)?")
_SECRET = re.compile(r"([?&](?:[\w-]*token|key|auth\w*|sig\w*)=)[^&\s'\"]+", re.I)


def technical(text: str) -> str:
    """The `details` of an error (behind "Details" in the app): the full technical words, minus secrets in URLs,
    the user's folders (only file names stay) and job ids."""
    if not text:
        return text
    t = _SECRET.sub(r"\1…", text)
    t = _URL.sub(lambda m: (re.match(r"[a-z]+:/{1,3}([^/?#\s]*)", m.group(0), re.I) or [None, "a web address"])[1]
                 or "a web address", t)
    t = _PATH.sub(lambda m: m.group(1) or "", t)
    t = _JOB_ID.sub("this job", t)
    return re.sub(r"\s{2,}", " ", t).strip()


def plain(text: str) -> str:
    """An error as the app shows it (M7a): no file paths, job ids or commands. The CLI keeps the full text, and the
    job's log (GET /v1/jobs/{id}/log, "Show log" in the app) has every detail."""
    if not text:
        return text
    t = text
    for pat, words in _CMD:
        t = pat.sub(words, t)
    t = _SEE_LOG.sub("Show log has the details", t)
    t = re.sub(r"`[^`]*\buv run\b[^`]*`", "", t)
    t = _URL.sub("", t)  # web addresses (and the tokens in them) never reach the app's message
    t = _FLAG.sub("", t)  # command-line flags (`--gpu manual`) are not the app's words
    t = re.sub(r"\s*\bfor url:?\s*(?=[.;,]|$)", "", t)
    t = _PATH.sub(lambda m: m.group(1).rstrip(".") or "the folder", t)
    t = _JOB_ID.sub("this job", t)
    t = re.sub(r"\(\s*(?:or|and|e\.g\.)?\s*\)", "", t)
    t = re.sub(r"\b(?:or|use|with|start the job with|try)\s*([.;,)]|$)", r"\1", t)
    t = re.sub(r"\s+([.,;:])", r"\1", t)
    t = re.sub(r":\s*(?=[.;,]|$)", "", t)  # "Import them again:." (what followed was a command): no dangling colon
    t = re.sub(r"([.;,])\1+", r"\1", t)
    return re.sub(r"\s{2,}", " ", t).strip()


GPU_SETTINGS = "Settings → Where voices are made"
KEYS = "Settings → Accounts and keys"
LLMS = "Settings → Language models"
DISK_WORDS = ("Your Mac is almost out of disk space.",
              "Free some space (Settings → Storage can delete old work files), then press Try again.")


def _app_words(code: str, message: str, action: str) -> tuple[str, str] | None:
    """The common failures in the app's words (M7a): what happened and what to do, no CLI or .env advice."""
    m, a = message.lower(), action.lower()
    who = next((w for t in (m, a) for w in ("Kaggle", "Colab") if w.lower() in t), None)
    if code == "results_missing":
        return ("The GPU results of this job are no longer on this computer.",
                "Press Try again: the dub is made again (parts already finished on the GPU are kept).")
    if code == "no_internet":
        return ("There is no internet connection.",
                "Check your Wi-Fi, then press Try again. A dub already running on the GPU goes on by itself.")
    if code == "llm_quota":
        return ("Today's free language-model requests are used up.",
                "The job goes on by itself when they come back (Gemini starts again at midnight Pacific time). "
                f"Another provider in {LLMS} (Groq and OpenRouter have free keys) adds more requests.")
    if code == "llm_unavailable":
        return ("The language models did not answer: they are busy right now.",
                f"Press Try again in a few minutes, or add another provider in {LLMS}.")
    if code == "llm_key_missing":
        return ("No language model is set up, and dubbing needs one to write the English script.",
                f"Add one in {LLMS} (Gemini and Groq have free keys, or use Ollama on this computer), "
                "then press Try again.")
    if code == "gpu_quota_exhausted" and who == "Kaggle":
        return ("Your weekly Kaggle GPU hours are used up.",
                f"They come back with Kaggle's weekly reset. Colab can run it meanwhile: pick it in {GPU_SETTINGS}, "
                "then press Try again.")
    if code == "gpu_quota_exhausted":
        return ("Your Colab compute units are used up.",
                f"Kaggle can run it instead (free, a few hours a week): add it in {GPU_SETTINGS}, then press Try again. "
                "Or wait for Colab's monthly units.")
    if code in ("gpu_auth_expired", "gpu_auth_missing") and who == "Kaggle":
        return ("Kaggle did not accept your key.",
                f"Make a new key at kaggle.com → Settings → API, paste it in {KEYS}, then press Try again.")
    if code in ("gpu_auth_expired", "gpu_auth_missing"):
        return ("You are signed out of Colab.", f"Sign in again in {KEYS}, then press Try again.")
    if code == "folder_denied":
        return ("macOS did not allow Kodama to open the folder this video is in.",
                "Open System Settings → Privacy & Security → Files and Folders, switch on the folder under Kodama, "
                "then press Try again. Or move the video to another folder (e.g. Movies) and add it again.")
    if code == "disk_full":
        return DISK_WORDS
    if code == "disk_low":
        return message, DISK_WORDS[1]
    return None


_EXC = re.compile(r"\b(?:[a-z_]+\.)*[A-Z][A-Za-z]*(?:Error|Exception|Exit|Interrupt|Transition|Timeout|Unavailable)\b:?")


def no_exception_names(msg: str, act: str) -> tuple[str, str]:
    """Raw exception names ("InvalidTransition: …", "RuntimeError") never reach the app: the words before one are
    kept, the rest goes behind Details (`public_error` keeps the raw text there)."""
    m = _EXC.search(msg)
    if not m:
        return msg, act
    head = msg[:m.start()].rstrip(" :|-—,(")
    head = head if len(head) >= 12 else "Something went wrong"
    if head.endswith(" with an error"):
        head = head[: -len(" with an error")]
    return head.rstrip(".") + ".", act if act and not _EXC.search(act) else "Press Try again; Details has the technical words."


def public_error(e: dict) -> dict:
    """An error for the app: the common failures in plain words, the rest without paths, ids or commands."""
    msg, act = str(e.get("message") or ""), str(e.get("action") or "")
    raw = " ".join(x for x in (msg, act) if x)
    w = _app_words(str(e.get("code") or ""), msg, act)
    if w:
        msg, act = w
    msg, act = no_exception_names(msg, act)
    out = {**e, "message": plain(msg), "action": plain(act)}
    det = technical(str(e.get("details") or raw))
    if det and det not in (out["message"], f"{out['message']} {out['action']}".strip()):
        out["details"] = det
    return out


@dataclass
class ErrorInfo:
    """Every error the user sees: what happened and what to do (PRODUCT_SPEC §1.3)."""
    code: str
    message: str
    action: str
    details: str = ""  # the technical words (shown behind "Details", secrets and folders removed)

    def to_dict(self) -> dict:
        d = asdict(self)
        if not d["details"]:
            d.pop("details")
        return d

    def public(self) -> dict:
        """For the app: plain words only (see `plain`)."""
        return public_error(self.to_dict())


@dataclass
class Event:
    type: str  # progress | warning | error | state | finished
    job: str | None
    data: dict[str, Any] = field(default_factory=dict)
    ts: float = field(default_factory=time.time)

    def to_dict(self) -> dict:
        return {"type": self.type, "job": self.job, "ts": round(self.ts, 3), **self.data}


Subscriber = Callable[[Event], None]


class EventBus:
    def __init__(self, keep: int = 500):
        self._subs: list[Subscriber] = []
        self._lock = threading.Lock()
        self.history: deque[Event] = deque(maxlen=keep)

    def subscribe(self, fn: Subscriber) -> Callable[[], None]:
        with self._lock:
            self._subs.append(fn)
        return lambda: self.unsubscribe(fn)

    def unsubscribe(self, fn: Subscriber) -> None:
        with self._lock:
            if fn in self._subs:
                self._subs.remove(fn)

    def publish(self, ev: Event) -> Event:
        with self._lock:
            self.history.append(ev)
            subs = list(self._subs)
        for fn in subs:
            try:
                fn(ev)
            except Exception:  # noqa: BLE001 - a broken listener must not stop the job
                pass
        return ev

    # helpers with the shapes from docs/API.md
    def progress(self, job: str, stage: str, chunk: int | None = None, chunks: int | None = None,
                 eta_s: float | None = None, message: str | None = None) -> Event:
        d = {"stage": stage, "chunk": chunk, "chunks": chunks, "eta_s": None if eta_s is None else round(eta_s)}
        if message:
            d["message"] = message
        return self.publish(Event("progress", job, d))

    def warning(self, job: str | None, code: str, message: str, details: str | None = None) -> Event:
        return self.publish(Event("warning", job, {"code": code, "message": message,
                                                   **({"details": details} if details else {})}))

    def error(self, job: str | None, err: ErrorInfo) -> Event:
        return self.publish(Event("error", job, {"error": err.to_dict()}))

    def state(self, job: str, state: str, previous: str | None = None, **extra) -> Event:
        return self.publish(Event("state", job, {"state": state, "previous": previous, **extra}))

    def resumed(self, job: str, reason: str, message: str) -> Event:
        """M7d: a job that waited for a quota reset continues by itself (the app may notify)."""
        return self.publish(Event("resumed", job, {"reason": reason, "message": message}))

    def finished(self, job: str, output: str | None, partial: bool = False) -> Event:
        return self.publish(Event("finished", job, {"output": output, "partial": partial}))


BUS = EventBus()  # the process-wide bus

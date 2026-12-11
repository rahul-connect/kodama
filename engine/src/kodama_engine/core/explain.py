"""M7e "What happened?": a failed job explained in plain words. Only the relevant log lines go to the language model,
and only after `scrub` removed keys, tokens, emails, file paths, web addresses and the user's names (docs/API.md,
docs/PERMISSIONS.md). Without a language model (or when it fails) the job's own plain message is the answer."""
from __future__ import annotations

import os
import re
from pathlib import Path

from pydantic import BaseModel

from .events import public_error

KEEP = 40  # log lines sent at most
ASK = None  # replaceable in tests: (step, items, render, schema, **kw) -> (answer, provider)

_KEY_ENVS = ("GEMINI_API_KEY", "GROQ_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY",
             "CUSTOM_LLM_API_KEY", "KAGGLE_API_TOKEN", "KAGGLE_KEY", "HF_TOKEN")
_PATTERNS = [
    (re.compile(r"(?i)\bbearer\s+\S+"), "Bearer [hidden]"),
    (re.compile(r"\bya29\.\S+"), "[key]"),  # Google OAuth access tokens
    (re.compile(r"\bAIza[0-9A-Za-z_\-]{20,}"), "[key]"),  # Google
    (re.compile(r"\b(?:gsk|sk|sk-ant|sk-or|KGAT|hf|ghp|gho|ya29)[_\-][0-9A-Za-z_\-.]{12,}"), "[key]"),
    (re.compile(r"(?i)\b(token|authorization|api[_-]?key|key|secret|password|passwd|cookie|sig)"
                r"(\s*[:=]\s*|\s+)['\"]?[^\s'\",;&]{6,}"), r"\1=[hidden]"),
    (re.compile(r"[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+"), "[email]"),
    (re.compile(r"\b(?:https?|wss?|file)://\S+", re.I), "[web address]"),
    (re.compile(r"""(?:~|/(?:Users|home|Volumes|private|var|tmp|opt|mnt|content|kaggle|root))(?:/[^\s'"`,;:()]+)+"""),
     "[path]"),
    (re.compile(r"\b[A-Za-z]:\\(?:[^\\\s'\"`,;:()]+\\?)+"), "[path]"),
    (re.compile(r"\b[0-9a-f]{32,}\b|\b[A-Za-z0-9_\-]{40,}\b"), "[id]"),  # hashes, long tokens
]
_RELEVANT = re.compile(r"error|fail|exception|traceback|warning|stopped|refused|denied|quota|limit|timeout|timed out|"
                       r"unavailable|not found|missing|no space|429|5\d\d|killed|out of memory|waiting", re.I)


def scrub(text: str, extra: list[str] | None = None) -> str:
    """Remove anything private from log text: key values set in this process, known key shapes, emails, paths,
    web addresses, long ids, plus `extra` words (the video's own name, the user's name)."""
    t = text
    for env in _KEY_ENVS:
        v = os.environ.get(env)
        if v and len(v) >= 6:
            t = t.replace(v, "[key]")
    for pat, rep in _PATTERNS:
        t = pat.sub(rep, t)
    for w in extra or []:
        if w and len(w) >= 3:
            t = re.sub(re.escape(w), "[name]", t, flags=re.I)
    return t


def relevant(log: str, keep: int = KEEP) -> list[str]:
    """The lines that say what went wrong: the last step's error lines and a little before them."""
    lines = [ln.rstrip() for ln in log.splitlines() if ln.strip()]
    if not lines:
        return []
    last = max((i for i, ln in enumerate(lines) if ln.startswith("=====")), default=0)
    tail = lines[last:]
    hits = {i for i, ln in enumerate(tail) if _RELEVANT.search(ln)}
    pick = sorted({k for i in hits for k in range(max(0, i - 2), min(len(tail), i + 2))} | set(range(max(0, len(tail) - 8), len(tail))))
    return [tail[i][:300] for i in pick][-keep:]


class _Explained(BaseModel):
    explanation: str
    steps: list[str]


SYSTEM = """You help a non-technical person who uses Kodama, a desktop app that dubs videos into English with AI
(their computer prepares the video, a free cloud GPU such as Google Colab or Kaggle makes the voices, a language model
writes the English script). A dub failed. From the error and the log lines, explain in 1-3 short plain sentences what
happened (no jargon, no blame), then give 1-4 concrete next steps the person can do in the app (e.g. "Press Try
again", "Open Settings → AI services and check the Gemini key", "Free up disk space"). Never ask for keys or passwords.
If the log is not clear, say so and suggest Try again and Show log. Answer as JSON {"explanation", "steps"}."""


def _ask():
    if ASK is not None:
        return ASK
    from .. import llm  # noqa: PLC0415

    return llm.ask


def explain(j, log_text: str) -> dict:
    """{"source": "llm" | "plain", "explanation", "steps", "provider", "sent": the lines that were sent}."""
    err = public_error(j.error) if j.error else None
    plain = {"source": "plain", "explanation": (err or {}).get("message") or "The dub stopped before it finished.",
             "steps": [s for s in [(err or {}).get("action") or "Press Try again; if it fails again, Show log has the details."] if s],
             "provider": None, "sent": []}
    names = [Path(j.file).stem, Path(j.file).parent.name, Path.home().name] if j.file else [Path.home().name]
    lines = [scrub(ln, names) for ln in relevant(log_text)]
    head = scrub(f"Error: {(err or {}).get('message', '')} | What to do: {(err or {}).get('action', '')} | "
                 f"code: {(err or {}).get('code', '')} | job state: {j.state.value}", names)
    items = [head, *lines]

    def render(part: list) -> str:
        return "\n".join(part)

    try:
        out, prov = _ask()("explain failure", items, render, _Explained, system=SYSTEM, temperature=0.2,
                           out_per_item=20, light=True)
    except Exception:  # noqa: BLE001 - no LLM / every provider failed: the plain message is the answer
        return {**plain, "sent": []}
    steps = [s.strip() for s in out.steps if s.strip()][:4]
    if not out.explanation.strip():
        return plain
    return {"source": "llm", "explanation": scrub(out.explanation.strip(), names), "steps": [scrub(s, names) for s in steps],
            "provider": prov, "sent": items}

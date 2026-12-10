"""Automatic GPU providers (milestone M2): run a job on a remote GPU without opening a notebook.

colab   the official Colab CLI (`uv tool install google-colab-cli`) with the user's Colab account:
        `colab new --gpu T4`, upload the job zip (+ a separate key file), start
        engine/colab/remote_job.sh detached, poll its log, download the results, `colab stop`.
        Keys: uploaded as their own file (/content/.dubpoc_keys), read and deleted by
        remote_job.sh before setup starts. Never in the job zip, a command line or `colab log`.
kaggle  the Kaggle CLI (>= 1.8, KAGGLE_API_TOKEN in .env): the job zip as a private dataset, a
        private GPU script kernel (internet on) that runs remote_job.sh, poll status + log,
        download the outputs. Kaggle cannot receive secrets through its API, so the GPU has no
        LLM key: lines that need a rewrite come back as "rewrite_requests", the Mac answers them,
        and a second (short, cached) run regenerates only those lines.

Resume: the job store keeps the remote handle (job.progress["remote"]). If the Mac stops or
loses its connection, `uv run job start <id>` re-attaches to the same remote run. If the remote
machine is lost, the next run starts from the last progress cache the Mac downloaded (Colab: after
every finished chunk; Kaggle: the outputs of the failed run), so finished lines are not redone.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path

from ..core import gpu_cache
from ..core.events import ErrorInfo
from ..core.store import Job
from ..paths import COLAB_DIR, DATA_ROOT
from .gpu import GPUProvider, GPUProviderError

MARK = "@@AIDUB@@"
SAVE_CACHE_S = 240  # packing + downloading the progress cache: a cache is a nice-to-have, never worth a stuck job
LOCAL_BIN = Path(os.environ.get("AIDUB_TOOLS_BIN") or Path.home() / ".local" / "bin")  # uv tool installs here


def env_value(name: str) -> str | None:
    """From the environment, else from the repo's .env (never printed)."""
    if os.environ.get(name):
        return os.environ[name]
    p = DATA_ROOT / ".env"
    if p.exists():
        for line in p.read_text().splitlines():
            if line.strip().startswith(f"{name}="):
                return line.split("=", 1)[1].strip().strip("'\"") or None
    return None


def tool(name: str, install: str) -> str:
    if os.environ.get("AIDUB_NO_REMOTE_TOOLS"):  # tests: never reach a real GPU account
        exe = None
    else:
        local = [LOCAL_BIN / n for n in (name, f"{name}.exe")]  # Windows: colab.exe, kaggle.exe
        exe = shutil.which(name) or next((str(p) for p in local if p.exists()), None)
    if not exe:
        # A release app installs these tools itself (AIDUB_TOOLS_BIN = its runtime folder): no command for the user.
        action = ("Reinstall Kodama's tools (Settings → Advanced), then start the job again."
                  if os.environ.get("AIDUB_TOOLS_BIN") else f"Install it once: `{install}`, then start the job again.")
        raise GPUProviderError(ErrorInfo(f"{name}_cli_missing", f"The {name} command-line tool is not installed.", action))
    return exe


def run(argv: list[str], *, env: dict | None = None, stdin: str | None = None, timeout: float = 900) -> tuple[int, str]:
    try:
        p = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout,
                           env={**os.environ, **(env or {})}, stdin=None if stdin is not None else subprocess.DEVNULL)
    except subprocess.TimeoutExpired as e:
        return 124, f"timed out after {timeout:.0f}s: {(e.stdout or '')[-500:]}"
    return p.returncode, (p.stdout or "") + (p.stderr or "")


def tail(text: str, n: int = 3) -> str:
    return " | ".join(l.strip() for l in text.strip().splitlines()[-n:])[-400:]


def clean_log(text: str) -> list[str]:
    """Log lines without progress-bar redraws (keep the last state of a \\r line)."""
    return [l.split("\r")[-1].rstrip() for l in text.split("\n") if l.split("\r")[-1].strip()]


CHUNK = re.compile(r"^\[chunk\] (\d+)/(\d+):")
STATE = re.compile(r"^== remote_state: (.+)$")


def progress_from_log(lines: list[str], h: dict) -> None:
    for l in lines:
        if m := CHUNK.match(l):
            h["chunk"], h["chunks"] = int(m[1]) - 1, int(m[2])  # chunk k started: k-1 finished
        elif m := STATE.match(l):
            h["remote_state"] = m[1]
        elif l.startswith("[job]") and "already finished" in l and (m := re.search(r"(\d+) chunk\(s\); (\d+) already", l)):
            h["chunks"], h["chunk"] = int(m[1]), int(m[2])


class RemoteGPU(GPUProvider):
    """A provider that runs the job by itself. The runner calls start, then poll until done,
    then fetch + release. `h` is the JSON handle kept in job.progress["remote"]."""
    poll_s = 30.0
    keys_on_gpu = True  # False: the Mac answers rewrite requests (second pass)

    def submit(self, job: Job, job_zip: Path) -> str:  # the runner drives remote providers itself
        raise NotImplementedError

    def check(self) -> None:
        """Raise GPUProviderError when it cannot work at all (tool or token missing): before any work."""
        self.exe()

    def exe(self) -> str:
        raise NotImplementedError

    def start(self, job: Job, job_zip: Path, cache: Path | None) -> dict: ...
    def poll(self, job: Job, h: dict) -> dict: ...  # h updated: remote_state, chunk(s), new log lines in h["new_log"]
    def fetch(self, job: Job, h: dict, dest: Path) -> Path | None: ...  # results zip (finished or partial)
    def save_cache(self, job: Job, h: dict, dest: Path) -> Path | None: ...
    def release(self, job: Job, h: dict) -> None: ...
    def usage_note(self) -> str | None:
        return None

    def balance(self) -> dict | None:
        """{"units": balance, "rate": units/hour now} from the provider itself, or None."""
        return None


# ===================================================================== Colab
COLAB_LOG = Path.home() / ".config" / "colab-cli" / "colab.log"


def scrub_colab_log() -> None:
    """The Colab CLI always writes a DEBUG log; the OAuth library can put Google tokens in it
    (token refresh / login responses). It cannot be switched off, so it is deleted after every CLI call."""
    try:
        COLAB_LOG.unlink(missing_ok=True)
    except OSError:
        pass


GPU_FLAG = {"Tesla T4": "T4", "T4": "T4", "NVIDIA L4": "L4", "L4": "L4", "A100": "A100", "NVIDIA A100": "A100"}


class ColabGPU(RemoteGPU):
    id, label = "colab", "Colab (automatic, your Colab account)"

    def exe(self) -> str:
        return tool("colab", "uv tool install google-colab-cli")

    def status(self) -> dict:
        try:
            self.exe()
        except GPUProviderError as e:
            return {"id": self.id, "status": "unavailable", "message": e.err.message}
        return {"id": self.id, "status": "ready", "message": "Colab CLI installed (login: `colab sessions` once)."}

    def colab(self, *args: str, stdin: str | None = None, timeout: float = 900) -> tuple[int, str]:
        try:
            return run([self.exe(), *args], stdin=stdin, timeout=timeout)
        finally:
            scrub_colab_log()  # after every call: the CLI rewrites it each time (also `colab usage` after release)

    def err(self, out: str, during: str) -> ErrorInfo:
        o, d = out.lower(), f"Colab, {during}: {tail(out)}"
        if "authorize colab-cli" in o or "authorization code" in o or "invalid_grant" in o or "reauth" in o \
                or "credentials" in o and ("expired" in o or "invalid" in o):
            return ErrorInfo("gpu_auth_expired", "You are signed out of Colab.",
                             "Sign in again in Settings → Accounts and keys, then press Try again.", d)
        if "compute unit" in o or "usage limit" in o or "quota" in o or "pay" in o and "colab" in o:
            return ErrorInfo("gpu_quota_exhausted", "Colab says your compute units are used up.",
                             "Wait for the monthly units, or let Kaggle run it (Settings → Where voices are made).", d)
        if "precondition failed" in o or "too many active sessions" in o:
            return ErrorInfo("gpu_unavailable", "Colab refused a new GPU: another Colab runtime of yours is still running.",
                             "Close your other Colab runtimes (in Colab: Runtime → Disconnect and delete runtime), "
                             "then press Try again.", d)
        if any(x in o for x in ("502", "503", "504", "readtimeout", "no backend", "not available", "unavailable",
                                "capacity", "could not allocate", "failed to allocate")):
            return ErrorInfo("gpu_unavailable", "Colab has no GPU of this type free right now.",
                             "Press Try again in a few minutes, or pick another GPU in Settings.", d)
        if "terms of service" in o or "tos" in o.split():
            return ErrorInfo("gpu_terms", "Colab wants you to accept its Terms of Service first.",
                             "Open Colab once in your browser and accept, then press Try again.", d)
        if "413" in o or "entity too large" in o or "connection" in o or "timed out" in o or "timeout" in o:
            return ErrorInfo("gpu_upload_failed", "The upload to Colab did not finish.",
                             "Press Try again: the parts already uploaded are kept.", d)
        return ErrorInfo("gpu_remote_failed", f"Colab stopped while {during}.",
                         "Press Try again: finished work is kept.", d)

    PIECE = 8 * 1024 * 1024  # one Colab upload / download request (the CLI sends a file as one base64 request)
    TRIES = 3
    WAIT_S = (5, 20, 60)

    def _send(self, session: str, local: str, remote: str, during: str, timeout: float = 600) -> None:
        """One small file, retried."""
        out = ""
        for i in range(self.TRIES):
            code, out = self.colab("upload", "-s", session, local, remote, timeout=timeout)
            if code == 0:
                return
            if self.err(out, during).code == "gpu_auth_expired":
                break
            time.sleep(self.WAIT_S[i] if self.retry_waits else 0)
        raise GPUProviderError(self.err(out, during))

    retry_waits = True  # tests switch the waits off

    def upload(self, session: str, local: Path, remote: str, during: str) -> None:
        """A file of any size: 8 MB pieces (each retried; pieces already there are not sent again), joined and checked
        (size + SHA-256) on the GPU. Short clips stay a single request."""
        size = local.stat().st_size
        if size <= self.PIECE:
            return self._send(session, str(local), remote, during)
        n = -(-size // self.PIECE)
        up = f"/content/up_{Path(remote).name}"
        code, out = self.colab("exec", "-s", session, "--timeout", "120", stdin=(
            "import os, json\n"
            f"d = {up!r}\n"
            "have = {f: os.path.getsize(os.path.join(d, f)) for f in os.listdir(d)} if os.path.isdir(d) else {}\n"
            f"print({MARK!r} + json.dumps(have))\n"), timeout=300)
        i = out.rfind(MARK)
        have = json.loads(out[i + len(MARK):].strip().splitlines()[0]) if code == 0 and i >= 0 else {}
        sha = hashlib.sha256()
        with local.open("rb") as f, tempfile.TemporaryDirectory(prefix="aidub_up_") as tmp:
            for k in range(n):
                block = f.read(self.PIECE)
                sha.update(block)
                name = f"{k:04d}"
                if have.get(name) == len(block):
                    continue
                piece = Path(tmp) / name
                piece.write_bytes(block)
                self._send(session, str(piece), f"{up}/{name}", f"{during} (part {k + 1} of {n})")
                piece.unlink()
        code, out = self.colab("exec", "-s", session, "--timeout", "600", stdin=(
            "import os, hashlib, shutil\n"
            f"d, dst, n = {up!r}, {remote!r}, {n}\n"
            "h = hashlib.sha256()\n"
            "with open(dst + '.tmp', 'wb') as o:\n"
            "    for k in range(n):\n"
            "        with open(os.path.join(d, '%04d' % k), 'rb') as f:\n"
            "            b = f.read(); h.update(b); o.write(b)\n"
            f"ok = h.hexdigest() == {sha.hexdigest()!r} and os.path.getsize(dst + '.tmp') == {size}\n"
            "if ok:\n"
            "    os.replace(dst + '.tmp', dst); shutil.rmtree(d, ignore_errors=True)\n"
            "else:\n"
            "    os.remove(dst + '.tmp'); shutil.rmtree(d, ignore_errors=True)\n"
            f"print({MARK!r} + ('joined' if ok else 'mismatch'))\n"), timeout=900)
        if code or f"{MARK}joined" not in out:
            raise GPUProviderError(self.err(out + "\nthe uploaded pieces did not match (they are sent again next time)"
                                            if f"{MARK}mismatch" in out else out, during))

    def download(self, session: str, remote: str, local: Path, timeout: float = 3600) -> bool:
        """A file of any size: split into 8 MB pieces on the GPU, each downloaded (retried), joined and checked."""
        code, out = self.colab("exec", "-s", session, "--timeout", "300", stdin=(
            "import os, hashlib, json\n"
            f"src, d, P = {remote!r}, {remote + '.pieces'!r}, {self.PIECE}\n"
            "if not os.path.exists(src):\n"
            f"    print({MARK!r} + 'null')\n"
            "else:\n"
            "    os.makedirs(d, exist_ok=True); h = hashlib.sha256(); n = 0\n"
            "    with open(src, 'rb') as f:\n"
            "        while b := f.read(P):\n"
            "            h.update(b); open(os.path.join(d, '%04d' % n), 'wb').write(b); n += 1\n"
            f"    print({MARK!r} + json.dumps({{'n': n, 'sha': h.hexdigest(), 'size': os.path.getsize(src)}}))\n"),
            timeout=600)
        i = out.rfind(MARK)
        info = json.loads(out[i + len(MARK):].strip().splitlines()[0]) if code == 0 and i >= 0 else None
        if not info:
            return False
        local.parent.mkdir(parents=True, exist_ok=True)
        tmp = local.with_suffix(local.suffix + ".part")
        sha = hashlib.sha256()
        with tmp.open("wb") as o, tempfile.TemporaryDirectory(prefix="aidub_dl_") as td:
            for k in range(info["n"]):
                piece = Path(td) / f"{k:04d}"
                for t in range(self.TRIES):
                    c, _ = self.colab("download", "-s", session, f"{remote}.pieces/{k:04d}", str(piece), timeout=600)
                    if c == 0 and piece.exists():
                        break
                    time.sleep(self.WAIT_S[t] if self.retry_waits else 0)
                else:
                    return False
                b = piece.read_bytes()
                sha.update(b)
                o.write(b)
                piece.unlink()
        self.colab("exec", "-s", session, "--timeout", "60",
                   stdin=f"import shutil; shutil.rmtree({remote + '.pieces'!r}, ignore_errors=True)\n", timeout=120)
        if sha.hexdigest() != info["sha"] or tmp.stat().st_size != info["size"]:
            tmp.unlink(missing_ok=True)
            return False
        tmp.replace(local)
        return True

    CLEAN = ("import shutil, os, glob\n"
             "for p in ['/content/out', '/content/job', '/content/remote.log', '/content/cache.tgz', '/content/cache_out.tgz',"
             " *glob.glob('/content/*_job*.zip')]:\n"
             "    shutil.rmtree(p, ignore_errors=True) if os.path.isdir(p) else (os.path.exists(p) and os.remove(p))\n"
             "print({mark!r} + 'clean')\n")

    def start(self, job: Job, job_zip: Path, cache: Path | None, reuse: str | None = None) -> dict:
        """A new session, or `reuse` = a session this app's previous Colab job handed over (models and
        environment already set up: setup_runtime.sh skips what is there)."""
        gpu = GPU_FLAG.get(job.options.get("gpu_type") or "Tesla T4", "T4")
        name = f"aidub-{job.id.replace('_', '-')}"
        if reuse:
            code, out = self.colab("exec", "-s", reuse, "--timeout", "120", stdin=self.CLEAN.format(mark=MARK), timeout=300)
            if code == 0 and f"{MARK}clean" in out:
                name = reuse
            else:  # the handed-over session is gone: a new one
                self.colab("stop", "-s", reuse, timeout=120)
                reuse = None
        if not reuse:
            self.colab("stop", "-s", name, timeout=120)  # a leftover session of an earlier attempt
            code, out = self.colab("new", "-s", name, "--gpu", gpu, timeout=600)
            if code:
                raise GPUProviderError(self.err(out, f"allocating a {gpu}"))
        before = self.balance()  # measured units: the balance before and after the run
        h = {"provider": self.id, "session": name, "gpu": gpu, "clip": job.clip_id, "offset": 0, "reused": bool(reuse),
             "units_before": before and before["units"],
             "started": time.time(), "chunk": 0, "chunks": None, "remote_state": "starting", "cache_chunk": 0}
        try:
            remote_zip = f"/content/{job_zip.name}"
            h["remote_state"] = "uploading"
            self.upload(name, job_zip, remote_zip, "uploading the video")
            if cache and cache.exists():
                self.upload(name, cache, "/content/cache.tgz", "uploading the saved progress")
                h["resumed_from_cache"] = True
            keys = {k: v for k in ("GEMINI_API_KEY", "GROQ_API_KEY") if (v := env_value(k))}
            if keys:  # its own small file, deleted locally at once and remotely by remote_job.sh
                fd, kp = tempfile.mkstemp(prefix="aidub_keys_")
                try:
                    with os.fdopen(fd, "w") as f:
                        f.write("".join(f"{k}={v}\n" for k, v in keys.items()))
                    code, out = self.colab("upload", "-s", name, kp, "/content/.dubpoc_keys", timeout=300)
                finally:
                    os.unlink(kp)
                if code:
                    raise GPUProviderError(self.err(out, "uploading the key file"))
            h["keys"] = sorted(keys)
            q = job.options.get("tts_quality", "fast")
            code, out = self.colab("exec", "-s", name, "--timeout", "120", stdin=(
                "import subprocess, zipfile, os\n"
                f"z = zipfile.ZipFile({remote_zip!r})\n"
                "open('/content/remote_job.sh', 'wb').write(z.read('job/remote_job.sh'))\n"
                "os.makedirs('/content/out', exist_ok=True)\n"
                f"subprocess.Popen(['setsid', 'nohup', 'bash', '/content/remote_job.sh', {remote_zip!r}, '/content/out',"
                f" '--tts-quality', {q!r}], stdout=open('/content/remote.log', 'ab'), stderr=subprocess.STDOUT,"
                f" stdin=subprocess.DEVNULL, start_new_session=True)\n"
                f"print({MARK!r} + 'started')\n"), timeout=600)
            if code or f"{MARK}started" not in out:
                raise GPUProviderError(self.err(out, "starting the worker"))
        except BaseException:
            self.release(job, h)
            raise
        return h

    POLL = """
import json, os, glob, subprocess
o = {offset}
f, log, size = '/content/remote.log', '', o
if os.path.exists(f):
    with open(f, 'rb') as fh:
        fh.seek(o); b = fh.read(300000); size = o + len(b)
    log = b.decode('utf-8', 'replace')
st = open('/content/out/remote_state').read().strip() if os.path.exists('/content/out/remote_state') else 'starting'
alive = subprocess.run(['pgrep', '-f', 'remote_job.sh'], capture_output=True).returncode == 0
print({mark!r} + json.dumps({{'state': st, 'alive': alive, 'size': size, 'log': log}}))
"""

    def poll(self, job: Job, h: dict) -> dict:
        code, out = self.colab("exec", "-s", h["session"], "--timeout", "120",
                               stdin=self.POLL.format(offset=h["offset"], mark=MARK), timeout=300)
        i = out.rfind(MARK)
        if code or i < 0:
            h["poll_failures"] = h.get("poll_failures", 0) + 1
            h["new_log"] = []
            e = self.err(out, "checking the run")
            if e.code == "gpu_auth_expired":
                raise GPUProviderError(e)
            if h["poll_failures"] >= 6:  # ~3 min without an answer: the VM is gone
                h["remote_state"] = "lost"
                h["lost_reason"] = tail(out)
            return h
        d = json.loads(out[i + len(MARK):].strip().splitlines()[0])
        h["poll_failures"], h["offset"] = 0, d["size"]
        h["new_log"] = clean_log(d["log"])
        progress_from_log(h["new_log"], h)
        h["remote_state"] = d["state"]
        if d["state"] in ("setup", "dubbing", "starting") and not d["alive"]:
            h["remote_state"] = "failed worker stopped"
        return h

    def fetch(self, job: Job, h: dict, dest: Path) -> Path | None:
        dest.mkdir(parents=True, exist_ok=True)
        out = dest / f"{job.clip_id}_results.zip"
        ok = self.download(h["session"], f"/content/out/{job.clip_id}_results.zip", out)
        return out if ok and out.exists() and zipfile.is_zipfile(out) else None

    def save_cache(self, job: Job, h: dict, dest: Path) -> Path | None:
        # only this job's own cache folder: a shared (reused) session also holds the caches of earlier jobs, and
        # packing all of them once took 20 min after the results were already here (M6b test, j_f816de)
        code, out = self.colab("exec", "-s", h["session"], "--timeout", str(SAVE_CACHE_S), stdin=(
            "import subprocess, os\n"
            f"r = subprocess.run('rm -f /content/cache_out.tgz; timeout {SAVE_CACHE_S - 15} tar czf /content/cache.tgz.part "
            f"-C /content/results_cache {shlex.quote(job.clip_id)} && "
            "mv /content/cache.tgz.part /content/cache_out.tgz', shell=True)\n"
            f"print({MARK!r} + str(os.path.getsize('/content/cache_out.tgz') if r.returncode == 0 else -1))\n"),
            timeout=SAVE_CACHE_S + 60)
        i = out.rfind(MARK)
        size = int(out[i + len(MARK):].split()[0]) if i >= 0 and not code else -1
        if size < 0 or size > 3e9:  # too big to keep moving around: a lost VM redoes the work
            return None
        dest.parent.mkdir(parents=True, exist_ok=True)
        part = dest.with_suffix(".dl")
        if not self.download(h["session"], "/content/cache_out.tgz", part):
            return None
        part.replace(dest)
        return dest

    def release(self, job: Job, h: dict) -> None:
        self.colab("stop", "-s", h["session"], timeout=300)

    # M7c: no stored environment on Colab yet (docs/API.md "Speed up GPU setup": not_available). It needs Google
    # Drive without a browser OK on every new runtime, i.e. Kodama's own Google sign-in (PRODUCT_SPEC §8, v2);
    # env_cache.py and setup_runtime.sh are ready for it (ENV_CACHE_IN / ENV_CACHE_OUT).

    SETUP_FILES = ("setup_runtime.sh", "runtime_cache.py", "env_cache.py", "speaker_embed.py", "vad.py")
    WARM = "aidub-warm"

    def warmup(self, gpu: str = "T4", poll_s: float = 15.0, max_s: float = 1800.0) -> str:
        """A new session that runs only setup_runtime.sh, no job (docs/API.md `POST /v1/gpu/warmup`). Blocks until
        it is set up and returns the session name; the next Colab job reuses it (setup then takes seconds)."""
        name = self.WARM
        self.colab("stop", "-s", name, timeout=120)
        code, out = self.colab("new", "-s", name, "--gpu", gpu, timeout=600)
        if code:
            raise GPUProviderError(self.err(out, f"allocating a {gpu}"))
        try:
            with tempfile.TemporaryDirectory() as d:
                zp = Path(d) / "setup.zip"
                with zipfile.ZipFile(zp, "w") as z:
                    for f in self.SETUP_FILES:
                        z.write(COLAB_DIR / f, f"job/{f}")
                code, out = self.colab("upload", "-s", name, str(zp), "/content/setup.zip", timeout=600)
                if code:
                    raise GPUProviderError(self.err(out, "uploading the setup files"))
            code, out = self.colab("exec", "-s", name, "--timeout", "120", stdin=(
                "import subprocess, zipfile, os\n"
                "zipfile.ZipFile('/content/setup.zip').extractall('/content')\n"
                "for f in ('/content/warmup_rc',):\n    os.path.exists(f) and os.remove(f)\n"
                "subprocess.Popen(['setsid', 'nohup', 'bash', '-c', 'SETUP_PREWARM=1 bash /content/job/setup_runtime.sh > "
                "/content/warmup.log 2>&1; echo $? > /content/warmup_rc'], stdin=subprocess.DEVNULL, "
                "stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, start_new_session=True)\n"
                f"print({MARK!r} + 'started')\n"), timeout=300)
            if code or f"{MARK}started" not in out:
                raise GPUProviderError(self.err(out, "starting the setup"))
            end = time.time() + max_s
            while time.time() < end:
                time.sleep(poll_s)
                code, out = self.colab("exec", "-s", name, "--timeout", "60", stdin=(
                    "import os\nf = '/content/warmup_rc'\n"
                    f"print({MARK!r} + (open(f).read().strip() if os.path.exists(f) else 'run'))\n"), timeout=200)
                i = out.rfind(MARK)
                rc = out[i + len(MARK):].split()[0] if i >= 0 and not code else "run"
                if rc == "0":
                    return name
                if rc != "run":
                    raise GPUProviderError(ErrorInfo("gpu_remote_failed", f"Colab: the GPU setup failed (exit {rc}).",
                                                     "Nothing to do: the next job sets the GPU up itself."))
            raise GPUProviderError(ErrorInfo("gpu_remote_failed", "Colab: the GPU setup took too long.",
                                             "Nothing to do: the next job sets the GPU up itself."))
        except BaseException:
            self.colab("stop", "-s", name, timeout=300)
            raise

    def usage_note(self) -> str | None:
        b = self.balance()
        return None if not b else f"{b['units']:.2f} compute units left"

    def balance(self) -> dict | None:
        code, out = self.colab("usage", timeout=120)
        m = re.search(r"balance:\s*([\d.]+)", out)
        if code or not m:
            return None
        r = re.search(r"rate:\s*([\d.]+)", out)
        return {"units": float(m[1]), "rate": float(r[1]) if r else None}


# ===================================================================== Kaggle
KAGGLE_RUN = '''# AI Dub Studio: one job on a Kaggle GPU (generated by the engine; see engine/colab/remote_job.sh)
import glob, os, shutil, subprocess, tarfile
OUT, ROOT = "/kaggle/working", "/kaggle/working/cache"
job = os.path.dirname(sorted(glob.glob("/kaggle/input/**/job/lines.json", recursive=True))[0])
os.makedirs("/content", exist_ok=True)
for c in glob.glob(os.path.join(os.path.dirname(job), "progress_cache*")):
    shutil.copy(c, "/content/cache.tgz")
rc = subprocess.call(["bash", os.path.join(job, "remote_job.sh"), job, OUT, *ARGS],
                     env={**os.environ, "RESULTS_ROOT": ROOT, **ENVCACHE})
if ENVCACHE:  # M7c: the environment is stored in the background; this run's output must hold it before it ends
    import json, time
    st, end = {}, time.time() + 1200
    while time.time() < end:
        try:
            st = json.load(open("/content/env_cache_state.json"))
        except (OSError, ValueError):
            st = {}
        if st.get("state") != "saving":
            break
        time.sleep(10)
    os.makedirs(os.path.join(OUT, "envcache"), exist_ok=True)
    json.dump(st, open(os.path.join(OUT, "envcache", "state.json"), "w"))
    print("environment cache:", st.get("state"), st.get("bytes"))
if os.path.isdir(ROOT):  # one file, downloaded only for a resume or a second (rewrite) pass
    with tarfile.open(os.path.join(OUT, "progress_cache.tgz"), "w:gz") as t:
        for d in os.listdir(ROOT):
            t.add(os.path.join(ROOT, d), arcname=d)
    shutil.rmtree(ROOT, ignore_errors=True)
print("remote_job.sh exit", rc)
'''


class KaggleGPU(RemoteGPU):
    id, label = "kaggle", "Kaggle (automatic, your Kaggle account)"
    keys_on_gpu = False
    poll_s = 45.0

    def exe(self) -> str:
        return tool("kaggle", "uv tool install 'kaggle>=1.8' --with six")

    def env(self) -> dict:
        tok = env_value("KAGGLE_API_TOKEN")
        if not tok:
            raise GPUProviderError(ErrorInfo("gpu_auth_missing", "No Kaggle API token.",
                                             "Create one at kaggle.com -> Settings -> API -> Generate New Token, "
                                             "and put KAGGLE_API_TOKEN=... in .env."))
        return {"KAGGLE_API_TOKEN": tok}

    def check(self) -> None:
        self.exe(), self.env()

    def kg(self, *args: str, timeout: float = 900) -> tuple[int, str]:
        return run([self.exe(), *args], env=self.env(), timeout=timeout)

    def status(self) -> dict:
        try:
            self.exe(), self.env()
        except GPUProviderError as e:
            return {"id": self.id, "status": "unavailable", "message": e.err.message}
        return {"id": self.id, "status": "ready", "message": "Kaggle CLI and token found."}

    def err(self, out: str, during: str) -> ErrorInfo:
        o, d = out.lower(), f"Kaggle, {during}: {tail(out)}"
        if "401" in o or "403" in o or "unauthorized" in o or "unauthenticated" in o or "invalid token" in o:
            return ErrorInfo("gpu_auth_expired", "Kaggle refused your API token (expired or revoked).",
                             "Make a new token at kaggle.com → Settings → API, paste it in Settings → Accounts and keys, "
                             "then press Try again.", d)
        if "quota" in o or "exceeded" in o and "gpu" in o:
            return ErrorInfo("gpu_quota_exhausted", "Your weekly Kaggle GPU hours are used up.",
                             "They come back with Kaggle's weekly reset; or let Colab run it (Settings → Where voices "
                             "are made).", d)
        if "phone" in o and "verif" in o:
            return ErrorInfo("gpu_account", "Kaggle needs a phone-verified account for GPU and internet.",
                             "Verify your phone on kaggle.com → Settings, then press Try again.", d)
        return ErrorInfo("gpu_remote_failed", f"Kaggle stopped while {during}.",
                         "Press Try again: finished work is kept.", d)

    def user(self) -> str:
        code, out = self.kg("config", "view", timeout=120)
        m = re.search(r"- username: (\S+)", out)
        if code or not m or m[1] == "None":
            raise GPUProviderError(self.err(out or "401 no username", "reading the account"))
        return m[1]

    def start(self, job: Job, job_zip: Path, cache: Path | None) -> dict:
        user = self.user()
        slug = f"aidub-{job.id.replace('_', '-')}"
        ec = gpu_cache.get(self.id) if gpu_cache.enabled(self.id) else None
        src = (ec or {}).get("source")
        kslug = slug
        if src and src == f"{user}/{slug}":  # a new version would replace the output that holds the stored copy
            kslug = f"{slug}-b"
        h = {"provider": self.id, "dataset": f"{user}/{slug}-job", "kernel": f"{user}/{kslug}", "clip": job.clip_id,
             "started": time.time(), "chunk": 0, "chunks": None, "remote_state": "uploading", "log_len": 0,
             "env_cache": bool(ec)}
        if src == h["kernel"]:
            src = None
        envc = {}
        if ec:
            envc = {"ENV_CACHE_OUT": "/kaggle/working/envcache", "ENV_CACHE_PREFIX": "kaggle"}
            if src:
                envc["ENV_CACHE_IN"] = "/kaggle/input"
                h["env_cache_source"] = src
        with tempfile.TemporaryDirectory(prefix="aidub_kaggle_") as tmp:
            ds, kd = Path(tmp) / "ds", Path(tmp) / "kernel"
            ds.mkdir(), kd.mkdir()
            shutil.copy2(job_zip, ds / job_zip.name)
            if cache and cache.exists():
                shutil.copy2(cache, ds / "progress_cache.tgz")
                h["resumed_from_cache"] = True
            (ds / "dataset-metadata.json").write_text(json.dumps(
                {"title": f"{slug}-job", "id": h["dataset"], "licenses": [{"name": "other"}]}))
            exists = self.kg("datasets", "status", h["dataset"], timeout=120)[1].strip().endswith("ready")
            code, out = (self.kg("datasets", "version", "-p", str(ds), "-m", f"job {time.strftime('%Y-%m-%d %H:%M')}",
                                 "--delete-old-versions", timeout=3600) if exists
                         else self.kg("datasets", "create", "-p", str(ds), timeout=3600))
            if code or "error" in out.lower() and "success" not in out.lower():
                raise GPUProviderError(self.err(out, "uploading the job as a private dataset"))
            for _ in range(60):  # the kernel must see this version, not the previous one
                if self.kg("datasets", "status", h["dataset"], timeout=120)[1].strip().endswith("ready"):
                    break
                time.sleep(10)
            q = job.options.get("tts_quality", "fast")
            (kd / "run.py").write_text(KAGGLE_RUN.replace("*ARGS", f"'--tts-quality', {q!r}")
                                       .replace("**ENVCACHE", f"**{envc!r}").replace("if ENVCACHE:", f"if {bool(envc)!r}:"))

            def meta(sources: list[str]) -> None:
                (kd / "kernel-metadata.json").write_text(json.dumps({
                    "id": h["kernel"], "title": kslug, "code_file": "run.py", "language": "python", "kernel_type": "script",
                    "is_private": True, "enable_gpu": True, "enable_internet": True, "machine_shape": "NvidiaTeslaT4",
                    "dataset_sources": [h["dataset"]], "competition_sources": [], "kernel_sources": sources}))
            meta([src] if src else [])
            code, out = self.kg("kernels", "push", "-p", str(kd), timeout=600)
            if src and (code or "successfully pushed" not in out):  # the stored copy's notebook is gone: without it
                gpu_cache.update(self.id, source=None, bytes=None, saved_at=None)
                h.pop("env_cache_source", None)
                (kd / "run.py").write_text((kd / "run.py").read_text().replace(", 'ENV_CACHE_IN': '/kaggle/input'", ""))
                meta([])
                code, out = self.kg("kernels", "push", "-p", str(kd), timeout=600)
            if code or "successfully pushed" not in out:
                raise GPUProviderError(self.err(out, "starting the GPU notebook"))
            if m := re.search(r"version (\d+)", out):
                h["version"] = int(m[1])
        h["remote_state"] = "queued"
        return h

    def poll(self, job: Job, h: dict) -> dict:
        code, out = self.kg("kernels", "status", h["kernel"], timeout=180)
        h["new_log"] = []
        if code:
            h["poll_failures"] = h.get("poll_failures", 0) + 1
            e = self.err(out, "checking the run")
            if e.code == "gpu_auth_expired" or h["poll_failures"] >= 8:
                raise GPUProviderError(e)
            return h
        h["poll_failures"] = 0
        st = (m[1].lower() if (m := re.search(r"KernelWorkerStatus\.(\w+)|has status \"(\w+)\"", out)) and m[1]
              else (m[2] or "").lower() if m else "")
        h["kaggle_status"] = st
        if st in ("running", "complete", "error", "cancel_acknowledged", "cancelrequested", "cancel_requested"):
            if st == "running" and not h.get("running_since"):
                h["running_since"] = time.time()
            code, txt = self.kg("kernels", "logs", h["kernel"], timeout=300)
            if code == 0 and len(txt) >= h["log_len"]:
                lines = clean_log(txt[h["log_len"]:])
                h["log_len"] = len(txt)
                h["new_log"] = lines
                progress_from_log(lines, h)
        if st == "queued":
            h["remote_state"] = "queued"
        elif st in ("complete", "error") or "cancel" in st:
            h["ended"] = h.get("ended") or time.time()
            rs = h.get("remote_state", "")
            if not (rs == "done" or rs.startswith("failed")):
                h["remote_state"] = "finished"  # read remote_state from the outputs
            if "cancel" in st:
                h["remote_state"] = "failed cancelled on kaggle.com"
        return h

    def outputs(self, h: dict, dest: Path, pattern: str) -> None:
        dest.mkdir(parents=True, exist_ok=True)
        self.kg("kernels", "output", h["kernel"], "-p", str(dest), "-o", "-q", "--file-pattern", pattern, timeout=3600)

    def fetch(self, job: Job, h: dict, dest: Path) -> Path | None:
        self.outputs(h, dest, rf"(remote_state|{re.escape(job.clip_id)}_results\.zip|envcache/state\.json)$")
        ecs = dest / "envcache" / "state.json"
        if h.get("env_cache") and ecs.exists():
            try:
                est = json.loads(ecs.read_text())
            except (OSError, ValueError):
                est = None
            if est and est.get("state") == "saved":  # this run's output now holds the stored copy
                gpu_cache.record_run(self.id, est, source=h["kernel"], key=est.get("key"))
            else:
                gpu_cache.record_run(self.id, est)
        shutil.rmtree(dest / "envcache", ignore_errors=True)
        st = dest / "remote_state"
        if st.exists() and h.get("remote_state") in ("finished", None):
            h["remote_state"] = st.read_text().strip()
        out = dest / f"{job.clip_id}_results.zip"
        return out if out.exists() and zipfile.is_zipfile(out) else None

    def save_cache(self, job: Job, h: dict, dest: Path) -> Path | None:
        tmp = dest.parent / "kaggle_cache_dl"
        shutil.rmtree(tmp, ignore_errors=True)
        self.outputs(h, tmp, r"(progress_cache\.tgz|^cache/.*)$")
        try:
            if (tmp / "progress_cache.tgz").exists():
                (tmp / "progress_cache.tgz").replace(dest)
                return dest
            if (root := tmp / "cache").exists():  # the run was cut off before it could pack its cache
                with tarfile.open(dest, "w:gz") as t:
                    for p in root.iterdir():
                        t.add(p, arcname=p.name)
                return dest
            return None
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def release(self, job: Job, h: dict) -> None:
        pass  # a Kaggle run ends by itself; the dataset version stays (private) for a resume

    def delete_cache(self, source: str) -> None:
        """Delete the private notebook whose output holds the stored environment (its job is finished)."""
        self.kg("kernels", "delete", source, "-y", timeout=300)


REMOTE = {"colab": ColabGPU, "kaggle": KaggleGPU}

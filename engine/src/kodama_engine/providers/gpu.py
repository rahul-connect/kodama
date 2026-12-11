"""GPUProvider: where separation + voice generation run (PRODUCT_SPEC §3).

manual        working: export the job zip (to the Drive folder when Google Drive for desktop is
              installed, else output/), you run engine/colab/dub_generate.ipynb, then import
              the results zip. Always available, also when automation breaks.
colab         working (M2): your Colab account through the official Colab CLI  } providers/remote.py:
kaggle        working (M2): your Kaggle account through the Kaggle CLI          } run, poll, import by themselves
local         M7d "This computer" (providers/local.py): NVIDIA >= 8 GB (CUDA) or Apple silicon >= 16 GB (MPS,
              experimental); offered only when core.local_gpu.assess() passes. `local_nvidia` is its old id.

GPU hours are taken from the results' report.json ("sessions", minutes per GPU session)
and counted per provider in the usage meter, each session once (also as Colab compute units).
"""

from __future__ import annotations

import json
import shutil
import zipfile
from abc import ABC, abstractmethod
from pathlib import Path

from ..core.events import ErrorInfo
from ..core.store import Job
from ..core.usage import Meter
from ..paths import DATA_ROOT


class GPUProviderError(Exception):
    def __init__(self, err: ErrorInfo):
        super().__init__(err.message)
        self.err = err


class GPUProvider(ABC):
    id: str
    label: str

    @abstractmethod
    def status(self) -> dict:
        """{"id", "status": ready | not_implemented | unavailable, "message"}"""

    @abstractmethod
    def submit(self, job: Job, job_zip: Path) -> str:
        """Hand the job zip to the GPU. Returns what happens next, in plain words."""

    def collect(self, job: Job) -> Path | None:
        """Results zip, when the provider can fetch it by itself (None: not yet / manual)."""
        return None


class ManualGPU(GPUProvider):
    id, label = "manual", "Manual (Colab notebook)"

    def __init__(self, export_dir: Path | None = None):
        self.export_dir = export_dir

    def status(self) -> dict:
        return {"id": self.id, "status": "ready", "message": "Export the job zip, run the notebook, import the results zip."}

    def target(self) -> Path | None:
        if self.export_dir:
            return self.export_dir
        from ..drive import drive_dir  # noqa: PLC0415

        return drive_dir()

    def where(self, job: Job) -> dict:
        """Where the user finds this job's zip for the notebook (docs/API.md "Manual GPU")."""
        z = DATA_ROOT / "output" / f"{job.clip_id}_job.zip"
        d = self.target()
        in_drive = bool(d is not None and (d / z.name).exists())
        return {"job_zip": str(z), "exists": z.exists(), "in_drive": in_drive}

    def submit(self, job: Job, job_zip: Path) -> str:
        if not job_zip.exists():
            raise GPUProviderError(ErrorInfo("job_zip_missing", f"The job zip {job_zip.name} is missing.",
                                             f"Prepare the job again: `uv run job start {job.id}`."))
        where = job_zip
        if (d := self.target()) is not None:
            d.mkdir(parents=True, exist_ok=True)
            where = d / job_zip.name
            if where.resolve() != job_zip.resolve():
                shutil.copy2(job_zip, where)
        return (f"Job zip ready: {where}\n"
                "  1. Colab: upload engine/colab/dub_generate.ipynb, GPU runtime, Runtime -> Run all"
                + ("" if where != job_zip else f" (upload {job_zip.name} when asked, or put it in My Drive/anime-dub/)") + "\n"
                f"  2. Then: uv run job import-results {job.id} <path to {job.clip_id}_results.zip>")


class NotImplementedGPU(GPUProvider):
    def __init__(self, pid: str, label: str, plan: str):
        self.id, self.label, self.plan = pid, label, plan

    def _err(self) -> ErrorInfo:
        return ErrorInfo("provider_not_implemented", f"{self.label} is not implemented yet ({self.plan}).",
                         "Use the manual GPU provider instead: `uv run job start <id> --gpu manual` "
                         "(export the job zip, run the Colab notebook, import the results).")

    def status(self) -> dict:
        return {"id": self.id, "status": "not_implemented", "message": self._err().message}

    def submit(self, job: Job, job_zip: Path) -> str:
        raise GPUProviderError(self._err())

    def collect(self, job: Job) -> Path | None:
        raise GPUProviderError(self._err())


PROVIDERS = {
    "manual": lambda: ManualGPU(),
    "local": lambda: _local(),
    "colab": lambda: _remote("colab"),
    "kaggle": lambda: _remote("kaggle"),
}


def _remote(pid: str) -> GPUProvider:
    from .remote import REMOTE  # noqa: PLC0415 - remote imports this module

    return REMOTE[pid]()


def _local() -> GPUProvider:
    from .local import LocalGPU  # noqa: PLC0415

    return LocalGPU()


ALIASES = {"local_nvidia": "local"}  # the M1 id of "This computer"


def get(pid: str) -> GPUProvider:
    pid = ALIASES.get(pid, pid)
    if pid not in PROVIDERS:
        raise GPUProviderError(ErrorInfo("unknown_provider", f"There is no GPU provider called {pid!r}.",
                                         f"Choose one of: {', '.join(PROVIDERS)}."))
    return PROVIDERS[pid]()


def read_results(zip_path: Path, clip_id: str | None) -> dict:
    """report.json of a results zip, after checking it belongs to this job."""
    if not zip_path.exists():
        raise GPUProviderError(ErrorInfo("results_missing", f"{zip_path} does not exist.",
                                         "Pass the path of the <clip>_results.zip the notebook saved."))
    try:
        with zipfile.ZipFile(zip_path) as z:
            report = json.loads(z.read("results/report.json"))
    except (zipfile.BadZipFile, KeyError, json.JSONDecodeError) as e:
        raise GPUProviderError(ErrorInfo("results_invalid", f"{zip_path.name} is not a results zip ({type(e).__name__}).",
                                         "Use the <clip>_results.zip the notebook saved, not the job zip.")) from e
    if clip_id and report.get("clip_id") not in (None, clip_id):
        raise GPUProviderError(ErrorInfo("results_wrong_job", f"{zip_path.name} is for clip {report.get('clip_id')}, "
                                         f"not {clip_id}.", "Import the results zip of this job's clip."))
    if not report.get("chunks"):
        raise GPUProviderError(ErrorInfo("results_empty", "These results contain no finished chunk yet.",
                                         "Let the notebook finish at least one chunk (cell 7 saves partial results)."))
    return report


def record_gpu_hours(meter: Meter, provider: str, job: Job, report: dict, units: bool = True) -> float:
    """Count every GPU session of the report once (sessions accumulate over a clip's runs).
    Returns the hours added now."""
    added = 0.0
    for i, s in enumerate(report.get("sessions") or []):
        note = f"session:{report.get('clip_id')}:{s.get('key', i)}:{s.get('gpu')}:{s.get('minutes')}"
        if meter.db.execute("SELECT 1 FROM usage WHERE kind = 'gpu' AND note = ?", (note,)).fetchone():
            continue
        h = float(s.get("minutes") or 0) / 60
        meter.record_gpu(provider, h, s.get("gpu"), job.id, note, units=units)
        added += h
    return added

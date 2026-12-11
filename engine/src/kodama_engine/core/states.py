"""Job states and the only transitions allowed between them (PRODUCT_SPEC §6).

queued -> preparing -> waiting_gpu -> dubbing -> assembling -> evaluating -> done
plus paused, failed and partial (a watchable file dubbed up to some point).

- pause: from any unfinished state; resume goes back to the state the job was paused in.
- cancel: -> failed with error code "cancelled" (the spec has no separate state).
- failed -> queued: start it again (each step is cached, so little work is repeated).
- partial: more GPU results can come in (-> dubbing) or the GPU queue resumes (-> waiting_gpu).
- dubbing -> waiting_gpu: the GPU session ended early (quota, disconnect) without results.
"""

from __future__ import annotations

from enum import Enum


class State(str, Enum):
    QUEUED = "queued"
    PREPARING = "preparing"
    WAITING_GPU = "waiting_gpu"
    DUBBING = "dubbing"
    ASSEMBLING = "assembling"
    EVALUATING = "evaluating"
    DONE = "done"
    PAUSED = "paused"
    FAILED = "failed"
    PARTIAL = "partial"


S = State
TRANSITIONS: dict[State, set[State]] = {
    S.QUEUED: {S.PREPARING, S.PAUSED, S.FAILED},
    S.PREPARING: {S.WAITING_GPU, S.ASSEMBLING, S.PAUSED, S.FAILED},  # -> assembling: subtitles only (M6b)
    S.WAITING_GPU: {S.DUBBING, S.PAUSED, S.FAILED},
    S.DUBBING: {S.ASSEMBLING, S.WAITING_GPU, S.PAUSED, S.FAILED},
    S.ASSEMBLING: {S.EVALUATING, S.PARTIAL, S.PAUSED, S.FAILED},
    S.EVALUATING: {S.DONE, S.PAUSED, S.FAILED},
    S.PARTIAL: {S.DUBBING, S.WAITING_GPU, S.PAUSED, S.FAILED, S.QUEUED},  # -> queued: re-dub
    S.PAUSED: {S.QUEUED, S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING, S.PARTIAL, S.FAILED},
    # -> assembling: from its GPU results; -> waiting_gpu: prepared; -> done: a stopped re-dub of fixes goes back to
    # the finished dub (Engine.next_batch)
    S.FAILED: {S.QUEUED, S.ASSEMBLING, S.WAITING_GPU, S.DONE},
    S.DONE: {S.QUEUED},  # re-dub after line fixes (POST /v1/jobs/{id}/redub)
}
FINAL = {S.DONE}
# states in which this machine itself is working (a crash leaves them stale)
LOCAL_WORK = {S.PREPARING, S.ASSEMBLING, S.EVALUATING}
STAGES = [S.QUEUED, S.PREPARING, S.WAITING_GPU, S.DUBBING, S.ASSEMBLING, S.EVALUATING, S.DONE]


class InvalidTransition(Exception):
    def __init__(self, job_id: str, a: State, b: State):
        super().__init__(f"job {job_id}: cannot go from {a.value} to {b.value}")
        self.job_id, self.src, self.dst = job_id, a, b


def can(a: State, b: State) -> bool:
    return b in TRANSITIONS[a]

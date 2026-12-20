"""Bounded FIFO queue for serialized session tasks (strict concurrency = 1)."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field
import time
from typing import Any

MAX_QUEUED_JOBS = 16


@dataclass
class QueuedJob:
    """One validated task waiting for the active task to finish."""

    task_id: int
    text: str
    mode: str | None = None
    provider: str | None = None
    decider: str | None = None
    user: bool = False
    routine_only: bool = False
    request_pointer: dict[str, float] | None = None
    enqueued_at: float = field(default_factory=time.monotonic)


class JobQueue:
    """Bounded FIFO queue of waiting tasks."""

    def __init__(self, max_size: int = MAX_QUEUED_JOBS) -> None:
        self.max_size = max_size
        self._q: deque[QueuedJob] = deque()

    def enqueue(self, job: QueuedJob) -> None:
        if len(self._q) >= self.max_size:
            raise ValueError(f"task queue is full (max {self.max_size})")
        self._q.append(job)

    def pop_next(self) -> QueuedJob | None:
        return self._q.popleft() if self._q else None

    def remove(self, task_id: int) -> QueuedJob | None:
        for i, job in enumerate(self._q):
            if job.task_id == task_id:
                del self._q[i]
                return job
        return None

    def drain_all(self) -> list[QueuedJob]:
        items = list(self._q)
        self._q.clear()
        return items

    def ids(self) -> list[int]:
        return [job.task_id for job in self._q]

    def __contains__(self, task_id: Any) -> bool:
        return any(job.task_id == task_id for job in self._q)

    def __len__(self) -> int:
        return len(self._q)

    def __bool__(self) -> bool:
        return bool(self._q)

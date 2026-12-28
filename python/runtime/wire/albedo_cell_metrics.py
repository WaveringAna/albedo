"""Optional per-execute facts. No arguments, IDs, exception values or output."""

from contextvars import ContextVar
from typing import Literal, TypedDict

type BindingError = Literal[
    "parallel_argument", "display_content", "output_limit", "run_timeout"
]


class Report(TypedDict, total=False, closed=True):
    cell_metrics_v1: dict[str, object]
    binding_errors_v1: dict[str, int]


class Observation:
    """Shared by tasks in this cell, including calls inside nested reruns."""

    def __init__(self) -> None:
        self._compiled = False
        self._counts = {
            "spawn_ok": 0,
            "spawn_missing": 0,
            "spawn_invalid": 0,
            "start_ok": 0,
            "start_missing": 0,
            "start_invalid": 0,
        }
        self._binding_errors = {
            "parallel_argument": 0,
            "display_content": 0,
            "output_limit": 0,
            "run_timeout": 0,
            "repeated": 0,
        }
        self._saturated = False

    def mark_compiled(self) -> None:
        self._compiled = True

    def selection(
        self,
        operation: Literal["spawn", "start"],
        outcome: Literal["ok", "missing", "invalid"],
    ) -> None:
        self._increment(self._counts, f"{operation}_{outcome}")

    def reject(self, reason: BindingError) -> None:
        if self._binding_errors[reason]:
            self._increment(self._binding_errors, "repeated")
        self._increment(self._binding_errors, reason)

    def _increment(self, counts: dict[str, int], key: str) -> None:
        if counts[key] < 65535:
            counts[key] += 1
        else:
            self._saturated = True

    def binding_errors(self) -> dict[str, int]:
        return self._binding_errors.copy()

    def snapshot(self, status: str, reason: str) -> dict[str, object]:
        stage = status
        if status == "error":
            stage = "runtime_error" if self._compiled else "compile_error"
        elif status == "interrupted" and reason in ("memory", "deadline"):
            stage = reason
        # A task may outlive its cell. Never hand a mutable counter to the
        # replay cache or let a late call change a settled observation.
        return {**self._counts, "saturated": self._saturated, "stage": stage}


current: ContextVar[Observation | None] = ContextVar("cell_metrics", default=None)


def reject(reason: BindingError) -> None:
    observation = current.get()
    if observation is not None:
        observation.reject(reason)


def compiled(observation: Observation | None) -> None:
    if observation is not None:
        observation.mark_compiled()


def finish(observation: Observation | None, status: str, reason: str = "") -> Report:
    if observation is None:
        return {}
    try:
        return {
            "cell_metrics_v1": observation.snapshot(status, reason),
            "binding_errors_v1": observation.binding_errors(),
        }
    except MemoryError:
        return {}

"""Explicit reusable prompt values; they are resolved before agent creation."""

from collections.abc import Awaitable, Sequence
from dataclasses import dataclass

from albedo_api import Host, PythonApi
from albedo_api import resolved as _resolved
from albedo_prompt_values import PROMPT_METADATA_LIMIT as PROMPT_METADATA_LIMIT
from albedo_prompt_values import (
    CompactionPolicy,
    PromptSet,
    PromptSource,
    compose,
    decode,
)
from albedo_prompt_values import normalize as normalize


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("prompts plugin not initialized")
    return _STATE.host


async def load_files(paths: Sequence[str]) -> PromptSet:
    """Read explicit UTF-8 Markdown files; no frontmatter or templates are
    interpreted."""
    if isinstance(paths, (str, bytes)) or not isinstance(paths, Sequence) or not paths:
        raise TypeError("load_files(paths) requires a non-empty sequence of paths")
    if len(paths) > 32 or any(
        not isinstance(path, str) or not path.strip() for path in paths
    ):
        raise ValueError("load_files accepts 1 to 32 non-empty paths")
    reply = await _host()("prompts.load_files", {"paths": list(paths)})
    if not isinstance(reply, dict):
        raise TypeError(
            f"expected dict for prompts.load_files, got {type(reply).__name__}"
        )
    # A file loader's reply names its sources and never a compaction policy.
    fields = {"sources": reply["sources"], "system": reply["system"]}
    return decode(fields, "prompts.load_files")


class Prompts:
    PromptSet = PromptSet
    PromptSource = PromptSource
    CompactionPolicy = CompactionPolicy
    compose = staticmethod(compose)
    load_files = staticmethod(load_files)


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    _STATE.host = api.host
    return _resolved({"prompts": Prompts()})

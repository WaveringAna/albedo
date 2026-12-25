"""Read-only access to the selected workspace persona catalog."""

import builtins
from collections.abc import Awaitable
from dataclasses import dataclass

from albedo_api import Host, PythonApi, Record
from albedo_api import resolved as _resolved
from albedo_prompt_values import PromptSet, decode


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("personas plugin not initialized")
    return _STATE.host


def _as_dict(value: object, label: str) -> dict[str, object]:
    if not isinstance(value, dict):
        raise TypeError(f"expected dict for {label}, got {type(value).__name__}")
    return value


class Personas:
    async def list(self, *, workspace: str | None = None) -> builtins.list[Record]:
        """List bounded metadata for personas visible in a workspace (default
        caller)."""
        arguments: dict[str, object] = (
            {} if workspace is None else {"workspace": workspace}
        )
        raw = await _host()("personas.list", arguments)
        if not isinstance(raw, list):
            raise TypeError(
                f"expected list from personas.list, got {type(raw).__name__}"
            )
        return [Record(_as_dict(item, "persona entry")) for item in raw]

    async def load(self, id: str, *, workspace: str | None = None) -> PromptSet:
        """Resolve one persona now as a PromptSet with descriptive provenance only."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("persona id must be a non-empty str")
        arguments: dict[str, object] = {"id": id.strip()}
        if workspace is not None:
            arguments["workspace"] = workspace
        return decode(await _host()("personas.load", arguments), "personas.load")


personas = Personas()


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    _STATE.host = api.host
    return _resolved({"personas": personas})

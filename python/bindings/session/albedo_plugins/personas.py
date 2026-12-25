"""Read-only access to the selected workspace persona catalog."""

import builtins
from collections.abc import Awaitable

from albedo_api import HostSlot, PythonApi, Record
from albedo_api import resolved as _resolved
from albedo_prompt_values import PromptSet, decode

_STATE = HostSlot("personas")


class Personas:
    async def list(self, *, workspace: str | None = None) -> builtins.list[Record]:
        """List bounded metadata for personas visible in a workspace (default
        caller)."""
        arguments: dict[str, object] = (
            {} if workspace is None else {"workspace": workspace}
        )
        return await _STATE.records("personas.list", arguments, Record)

    async def load(self, id: str, *, workspace: str | None = None) -> PromptSet:
        """Resolve one persona now as a PromptSet with descriptive provenance only."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("persona id must be a non-empty str")
        arguments: dict[str, object] = {"id": id.strip()}
        if workspace is not None:
            arguments["workspace"] = workspace
        return decode(await _STATE("personas.load", arguments), "personas.load")


personas = Personas()


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    _STATE.host = api.host
    return _resolved({"personas": personas})

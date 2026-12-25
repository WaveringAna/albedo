"""Query the human peer bound to this session's Honcho enrollment."""

from albedo_api import HostError, HostSlot, PythonApi, reply_as, scoped_host

_STATE = HostSlot("honcho")


class Honcho:
    async def ask(self, question: str) -> str:
        """Ask about remembered preferences or previous conversations."""
        reply = await _STATE("honcho.ask", {"question": question})
        return reply_as(str, reply, "honcho.ask")

    async def status(self) -> dict[str, object]:
        """Session enrollment, pending deliveries, and pause reason."""
        return await _STATE.dict_reply("honcho.status", {})


class HonchoError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, HonchoError)
    return {"honcho": Honcho(), "HonchoError": HonchoError}

import builtins

from albedo_api import HostSlot, PythonApi, Record


class Vent(Record):
    id: int
    title: str
    topic: str
    message: str
    suggestion: str
    reply: str
    status: str
    session: str | None
    cwd: str
    created_at: str
    resolution: str
    resolved_by: str | None


_STATE = HostSlot("paperclips")


class Paperclips:
    async def vent(
        self, topic: str, message: str, suggestion: str = "", title: str = ""
    ) -> Vent:
        """Record one complaint for the user to review in /paperclips."""
        arguments = {
            "topic": topic,
            "message": message,
            "suggestion": suggestion,
            "title": title,
        }
        return Vent(await _STATE.dict_reply("paperclips.vent", arguments))

    async def list(self, limit: int = 20) -> builtins.list[Vent]:
        """Recent vents from every session, newest first."""
        return await _STATE.records("paperclips.list", {"limit": limit}, Vent)

    async def resolve(self, id: int, note: str) -> Vent:
        """Close an open or acknowledged vent your change fixed."""
        arguments: dict[str, object] = {"id": id, "note": note}
        return Vent(await _STATE.dict_reply("paperclips.resolve", arguments))


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"paperclips": Paperclips()}

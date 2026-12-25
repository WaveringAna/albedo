"""`lcm`: this session's stored LCM folds and the transcript rows they cover."""

from albedo_api import HostSlot, PythonApi, Record, nested_record

_STATE = HostSlot("lcm")


async def _call(method: str, args: dict[str, object]) -> Record:
    return nested_record(await _STATE.dict_reply("lcm." + method, args))


class Lcm:
    """Read-only, paged access to stored LCM summary nodes."""

    async def list(self, limit: int = 20, offset: int = 0) -> Record:
        """A page of every stored fold: id, depth, seq range, cut_off, when, preview."""
        return await _call("list", {"limit": limit, "offset": offset})

    async def grep(
        self,
        pattern: str,
        limit: int = 10,
        offset: int = 0,
        summary_id: int | None = None,
    ) -> Record:
        """Transcript rows and summaries containing `pattern`, case-insensitively."""
        return await _call(
            "grep",
            {
                "pattern": pattern,
                "limit": limit,
                "offset": offset,
                "summary_id": summary_id,
            },
        )

    async def describe(self, id: int) -> Record:
        """One node: its summary, source range, cut_off and children."""
        return await _call("describe", {"id": id})

    async def expand(self, id: int, offset: int = 0, limit: int = 4000) -> Record:
        """A page of the original rows one node covers, as text."""
        return await _call("expand", {"id": id, "offset": offset, "limit": limit})


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"lcm": Lcm()}

"""`transcript`: this session's durable transcript rows, archived ones included."""

from albedo_api import HostSlot, PythonApi, Record, nested_record

_STATE = HostSlot("transcript")


async def _call(method: str, args: dict[str, object]) -> Record:
    return nested_record(await _STATE.dict_reply("transcript." + method, args))


class Transcript:
    """Read-only, paged search and reads over this session's transcript."""

    async def grep(
        self,
        pattern: str,
        limit: int = 10,
        offset: int = 0,
        after_seq: int | None = None,
        before_seq: int | None = None,
    ) -> Record:
        """Rows containing `pattern`, case-insensitively, oldest first."""
        return await _call(
            "grep",
            {
                "pattern": pattern,
                "limit": limit,
                "offset": offset,
                "after_seq": after_seq,
                "before_seq": before_seq,
            },
        )

    async def read(
        self, seq: int, through: int | None = None, offset: int = 0, limit: int = 4000
    ) -> Record:
        """A page of rows as text from `seq` on, or through row `through`."""
        return await _call(
            "read",
            {"seq": seq, "through": through, "offset": offset, "limit": limit},
        )


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"transcript": Transcript()}

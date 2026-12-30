import builtins

from albedo_api import HostError, HostSlot, PythonApi, Record, scoped_host


class WorkItem(Record):
    """One ledger item: item.id and item["id"] both work."""

    id: int
    title: str
    notes: str
    status: str
    parent: int | None
    sessions: list[str]
    run: str | None
    revision: int
    workspace: str  # where it was filed: this workspace or a linked one


_STATE = HostSlot("work")


def _session_id(value: object) -> str:
    target = getattr(value, "id", value)
    if not isinstance(target, str) or not target.strip():
        raise TypeError("sessions expects session ids or agent handles")
    return target.strip()


class Work:
    async def list(self, after: int = 0, limit: int = 50) -> builtins.list[WorkItem]:
        return await _STATE.records(
            "work.list", {"after": after, "limit": limit}, WorkItem
        )

    async def get(self, id: int) -> WorkItem:
        return WorkItem(await _STATE.dict_reply("work.get", {"id": id}))

    async def create(
        self, title: str, notes: str = "", parent: int | None = None
    ) -> WorkItem:
        return WorkItem(
            await _STATE.dict_reply(
                "work.create", {"title": title, "notes": notes, "parent": parent}
            )
        )

    async def update(self, id: int, *, revision: int, **changes: object) -> WorkItem:
        allowed = {"title", "notes", "status", "sessions", "run"}
        if unknown := changes.keys() - allowed:
            raise ValueError("unknown work fields: " + repr(unknown))
        if "sessions" in changes:
            value = changes["sessions"]
            members = value if isinstance(value, (list, tuple)) else [value]
            changes["sessions"] = [_session_id(member) for member in members]
        return WorkItem(
            await _STATE.dict_reply(
                "work.update", {"id": id, "revision": revision, **changes}
            )
        )

    async def delete(self, id: int, *, revision: int) -> WorkItem:
        """Remove an item at the revision you last read; one with sub-items stays."""
        return WorkItem(
            await _STATE.dict_reply("work.delete", {"id": id, "revision": revision})
        )


class WorkError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, WorkError)
    return {"work": Work(), "WorkError": WorkError}

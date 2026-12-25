"""The session checklist: the model's binding to the checklist extension's
`checklist.*` host route (extensions/checklist/src/albedo_ext_checklist)."""

from typing import TypedDict

from albedo_api import HostSlot, PythonApi

_STATE = HostSlot("checklist")


class ChecklistItem(TypedDict):
    id: int
    text: str
    done: bool
    created_at: str


def _as_item(raw: object) -> ChecklistItem:
    match raw:
        case {
            "id": int() as item_id,
            "text": str() as text,
            "done": bool() as done,
            "created_at": str() as created_at,
        } if not isinstance(item_id, bool):
            return {
                "id": item_id,
                "text": text,
                "done": done,
                "created_at": created_at,
            }
        case _:
            raise TypeError(f"invalid checklist item from host: {raw!r}")


class Checklist:
    """Session checklist. Items are dicts with id, text, done, and
    created_at."""

    async def add(self, text: str) -> ChecklistItem:
        """Add an open item; returns it with its id."""
        return _as_item(await _STATE("checklist.add", {"text": text}))

    async def items(self) -> list[ChecklistItem]:
        """Session checklist items, open ones first."""
        return [
            _as_item(item) for item in await _STATE.list_reply("checklist.items", {})
        ]

    async def check(self, id: int) -> ChecklistItem:
        """Check off one of this session's items once it is done. Only the
        50 most recently checked items are kept."""
        return _as_item(await _STATE("checklist.check", {"id": id}))


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"checklist": Checklist()}

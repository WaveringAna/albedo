"""File output values shared by file, memory, and remote bindings."""

import re
from collections.abc import Iterable
from typing import Any, override

from albedo_api import ReadyList

LISTED_ROW = re.compile(r"^([1-9]\d*):(?: |$)", re.MULTILINE)


class Rows(ReadyList[Any]):
    """A list that prints one row per line, so a REPL result reads like output.
    Like Text, it may be awaited or used directly."""

    def __init__(
        self,
        items: Iterable[object] = (),
        *,
        truncated: bool = False,
        note: str = "",
    ) -> None:
        super().__init__(items)
        self.truncated = truncated
        self.note = note

    @override
    def __repr__(self) -> str:
        if not self:
            return f"[]\n{self.note}" if self.note else "[]"
        body = "\n".join(str(item) for item in self)
        return body + ("\n[truncated]" if self.truncated else "")

    __str__ = __repr__


def refuse_listing(content: str) -> None:
    """Raise ValueError when `content` is mostly `Files.read` rows: numbered
    lines in rising order, however the text beside the numbers was changed."""
    numbers = [int(row) for row in LISTED_ROW.findall(content)]
    lines = content.count("\n") + (not content.endswith("\n"))
    if len(numbers) * 2 <= lines or any(
        after <= before for before, after in zip(numbers, numbers[1:], strict=False)
    ):
        return
    raise ValueError(
        f"content is a files.read listing (numbered lines {numbers[0]}-{numbers[-1]}), "
        "not file text. files.cat(path) returns the text to transform, files.edit "
        "changes part of a file, and Path(path).write_text(content) writes this as is"
    )

"""`transcript`: this session's durable transcript rows, archived ones included."""

import asyncio

from albedo_api import HostSlot, PythonApi, Record, Text, nested_record
from albedo_passages import answer, shown, stems

ASK_ROWS = 40
PAGE_CHARS = 8000
ROW_CHARS = 400_000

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

    async def ask(
        self, question: str, row: int | None = None, max_chars: int = 1600
    ) -> Text:
        """The lines that answer `question`, numbered: of row `row`, or of the
        rows of the whole transcript that match it best. A row that fits in
        `max_chars` comes back whole."""
        words = stems(question)
        if not words:
            raise ValueError("the question needs at least one searchable word")
        if not 200 <= max_chars <= 20_000:
            raise ValueError("200 <= max_chars <= 20000")
        if row is None:
            found = await _STATE(
                "transcript.ranked", {"words": words, "limit": ASK_ROWS}
            )
            if not isinstance(found, list):
                raise TypeError("transcript.ranked must return a list")
            rows = sorted(seq for seq in found if isinstance(seq, int))
        else:
            rows = [row]
        texts = dict(
            zip(
                map(str, rows),
                await asyncio.gather(*(self._lines(seq) for seq in rows)),
                strict=True,
            )
        )
        if row is not None:
            whole = "\n".join(texts[str(row)])
            if len(whole) <= max_chars:
                return Text(f"{whole}\n[that is all of row {row}]")
        picked = await answer(
            _STATE, question, "a conversation's transcript", texts, max_chars
        )
        notes = [f"[{picked.note}]"] if picked.note else []
        if not picked.kept:
            where = f"row {row}" if row is not None else "the transcript"
            return Text("\n".join([f"[nothing in {where} matched]", *notes]))
        if row is not None:
            lines, kept = texts[str(row)], picked.kept[str(row)]
            notes.append(
                f"[{len(kept)} of {len(lines)} lines of row {row}; ask it something "
                f"else, or transcript.read({row}) for the rest]"
            )
            return Text("\n".join([*shown(lines, kept), *notes]))
        blocks = [
            line
            for name, kept in picked.kept.items()
            for line in (f"[row {name}]", *shown(texts[name], kept))
        ]
        notes.append("[best row first; ask a row by its number for more of it]")
        return Text("\n".join([*blocks, *notes]))

    async def _lines(self, seq: int) -> list[str]:
        """A row's text, without the header `read` puts over it."""
        parts: list[str] = []
        offset: object = 0
        while isinstance(offset, int) and offset < ROW_CHARS:
            page = await self.read(seq, through=seq, offset=offset, limit=PAGE_CHARS)
            parts.append(str(page["content"]))
            offset = page["next_offset"]
        return "".join(parts).split("\n")[1:]


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"transcript": Transcript()}

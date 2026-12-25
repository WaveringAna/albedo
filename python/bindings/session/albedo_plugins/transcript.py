"""`transcript`: this session's durable transcript rows, archived ones included."""

from albedo_api import HostError, HostSlot, PythonApi, Record, Text, nested_record
from albedo_passages import POOL_CHARS, answer, pick, shown, stems

SOURCE = "a conversation's transcript"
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
        if row is not None:
            return await self._ask_row(question, row, max_chars)
        near, away = await self._near(question)
        texts, places = await self._passages(words, near)
        picked = await pick(
            _STATE, question, SOURCE, texts, places, max_chars=max_chars
        )
        notes = [f"[{note}]" for note in (away, picked.note) if note]
        if not picked.kept:
            return Text("\n".join(["[nothing in the transcript matched]", *notes]))
        blocks = [
            line
            for name, kept in picked.kept.items()
            for line in (f"[row {name}]", *shown(texts[name], kept))
        ]
        notes.append("[best row first; ask a row by its number for more of it]")
        return Text("\n".join([*blocks, *notes]))

    async def _ask_row(self, question: str, row: int, max_chars: int) -> Text:
        lines = await self._lines(row)
        whole = "\n".join(lines)
        if len(whole) <= max_chars:
            return Text(f"{whole}\n[that is all of row {row}]")
        name = str(row)
        picked = await answer(_STATE, question, SOURCE, {name: lines}, max_chars)
        notes = [f"[{picked.note}]"] if picked.note else []
        if not picked.kept:
            return Text("\n".join([f"[nothing in row {row} matched]", *notes]))
        kept = picked.kept[name]
        notes.append(
            f"[{len(kept)} of {len(lines)} lines of row {row}; ask it something "
            f"else, or transcript.read({row}) for the rest]"
        )
        return Text("\n".join([*shown(lines, kept), *notes]))

    async def _near(self, question: str) -> tuple[object, str]:
        """Where the passages nearest in meaning are, best first, or none and why
        when they could not be looked for."""
        try:
            return await _STATE("ask.near", {"question": question}), ""
        except HostError as error:
            return [], f"rows found by words alone: {error}"

    async def _passages(
        self, words: list[str], near: object
    ) -> tuple[dict[str, list[str]], list[tuple[str, int]]]:
        """The rows whose passages match `words` best or are in `near`, blank
        where no passage was picked, and the places of the lines that were."""
        found = nested_record(
            await _STATE(
                "transcript.passages",
                {"words": words, "near": near, "bytes": POOL_CHARS},
            )
        )
        if not isinstance(found, list):
            raise TypeError("transcript.passages must return a list")
        texts: dict[str, list[str]] = {}
        places: list[tuple[str, int]] = []
        for row in found:
            name = str(row.seq)
            text = texts[name] = [""] * row.lines
            for passage in row.passages:
                until = passage.line + len(passage.lines)
                text[passage.line : until] = passage.lines
                places.extend((name, n) for n in range(passage.line, until))
        return texts, places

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

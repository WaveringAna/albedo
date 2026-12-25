"""Project-scoped Markdown memory with literal and full-text recall.

The files live on the daemon's machine, wherever this kernel runs, and every
call goes through the memory host route. Reads of a linked workspace's memory
come back with it; writes always land in this workspace's own.
"""

import re
import time
from collections.abc import Callable
from contextlib import closing
from typing import Self
lazy import sqlite3  # only search needs it; not worth every kernel's boot

from albedo_api import PythonApi, Text, reply_as
from albedo_file_values import Rows


class MemoryText(Text):
    """Memory text with the revision it was read at, and whether the read was
    capped. A capped read has no revision to save back with; a write result is
    a path whose .revision and .previous name the new and replaced versions."""

    __slots__ = ("revision", "previous", "truncated")
    revision: str | None
    previous: str | None
    truncated: bool

    def __new__(
        cls,
        text: str,
        *,
        revision: str | None = None,
        previous: str | None = None,
        truncated: bool = False,
    ) -> Self:
        value = super().__new__(cls, text)
        value.revision = revision
        value.previous = previous
        value.truncated = truncated
        return value


class Memory:
    def __init__(self, host: Callable[[str, dict[str, object]], object]) -> None:
        self._host = host

    def _host_str(self, method: str, args: dict[str, object]) -> str:
        return reply_as(str, self._host(method, args), method)

    def _host_dict(self, method: str, args: dict[str, object]) -> dict[str, object]:
        return reply_as(dict, self._host(method, args), method)

    def _written(self, method: str, args: dict[str, object]) -> MemoryText:
        reply = self._host_dict(method, args)
        path, revision, previous = (
            reply.get("path"),
            reply.get("revision"),
            reply.get("previous"),
        )
        if not isinstance(path, str) or not isinstance(revision, str):
            raise TypeError(f"malformed {method} reply")
        if not isinstance(previous, str):
            raise TypeError(f"malformed {method} reply")
        return MemoryText(path, revision=revision, previous=previous)

    def read(self, max_chars: int = 16000) -> MemoryText:
        """Read curated memory. `.revision` names the version to pass to
        save()/edit(); it is None when the text was truncated."""
        if not 0 < max_chars <= 1_100_000:
            raise ValueError("0 < max_chars <= 1100000")
        reply = self._host_dict("memory.read_versioned", {})
        content = reply.get("text")
        revision = reply.get("revision")
        if not isinstance(content, str) or not isinstance(revision, str):
            raise TypeError("malformed memory.read_versioned reply")
        truncated = len(content) > max_chars
        suffix = "\n[truncated; raise max_chars to read more]" if truncated else ""
        return MemoryText(
            content[:max_chars] + suffix,
            revision=None if truncated else revision,
            truncated=truncated,
        )

    def save(self, text: str, revision: str | None = None) -> MemoryText:
        """Atomically replace curated memory. With `revision`, refuse when
        memory changed since that read; the result names the new .revision
        and the .previous one."""
        return self._written(
            "memory.save_checked", {"text": text, "revision": revision}
        )

    def edit(self, old: str, new: str, revision: str | None = None) -> MemoryText:
        """Replace one unique occurrence of `old` with `new` in place."""
        return self._written(
            "memory.edit", {"old": old, "new": new, "revision": revision}
        )

    def restore(self, revision: str) -> MemoryText:
        """Restore a kept memory revision atomically."""
        return self._written("memory.restore", {"revision": revision})

    def append(self, text: str) -> Text:
        return Text(self._host_str("memory.append", {"text": text}))

    def journal(self, text: str) -> Text:
        day = time.strftime("%Y-%m-%d")
        return Text(self._host_str("memory.journal", {"date": day, "text": text}))

    def _documents(self) -> tuple[list[tuple[str, str]], bool]:
        """(name, text) for every memory and journal file this workspace
        reads; a linked workspace's names lead with it."""
        answer = self._host_dict("memory.documents", {})
        documents = reply_as(list, answer["documents"], "memory.documents")
        named: list[tuple[str, str]] = []
        for entry in documents:
            document = reply_as(dict, entry, "memory.documents entry")
            path = document["path"]
            workspace = document["workspace"]
            text = document["text"]
            if (
                not isinstance(path, str)
                or not isinstance(workspace, str)
                or not isinstance(text, str)
            ):
                raise TypeError("malformed memory document entry")
            name = path if workspace == answer["own"] else f"[{workspace}] {path}"
            named.append((name, text))
        return named, bool(answer["truncated"])

    def grep(self, term: str, limit: int = 20) -> Rows:
        if not term or not 1 <= limit <= 100:
            raise ValueError("term must be nonempty and 1 <= limit <= 100")
        documents, cut = self._documents()
        folded_term = term.casefold()
        matches = []
        for name, content in documents:
            for number, line in enumerate(content.splitlines(), 1):
                if folded_term in line.casefold():
                    matches.append(f"{name}:{number}: {line[:500]}")
                    if len(matches) == limit:
                        return Rows(matches, truncated=True)
        return Rows(matches, truncated=cut)

    def search(self, query: str, limit: int = 20) -> Rows:
        """FTS5 ranks paragraphs, including multiline entries, without a stale index."""
        if not query.strip() or not 1 <= limit <= 100:
            raise ValueError("query must be nonempty and 1 <= limit <= 100")

        documents, cut = self._documents()
        with closing(sqlite3.connect(":memory:")) as db, db:
            db.execute(
                "CREATE VIRTUAL TABLE notes "
                "USING fts5(path UNINDEXED, line UNINDEXED, body)"
            )
            for name, content in documents:
                for match in re.finditer(
                    r"(?s)\S.*?(?=\n[ \t]*\n|\s*\Z)", content, re.S
                ):
                    line = content.count("\n", 0, match.start()) + 1
                    db.execute(
                        "INSERT INTO notes VALUES (?, ?, ?)",
                        (name, line, match.group()[:100_000]),
                    )
            try:
                rows = db.execute(
                    "SELECT path, line, snippet(notes, 2, '[', ']', '…', 16) "
                    "FROM notes WHERE notes MATCH ? ORDER BY rank LIMIT ?",
                    (query, limit),
                ).fetchall()
            except sqlite3.OperationalError as exc:
                raise ValueError(f"invalid full-text query: {exc}") from exc
        return Rows(
            (
                f"{path}:{line}: {snippet.replace(chr(10), ' ')[:500]}"
                for path, line, snippet in rows
            ),
            truncated=cut,
        )


def setup(api: PythonApi) -> dict[str, object]:
    if api.host_now is None:
        raise RuntimeError("this host cannot answer synchronous memory calls")
    return {"memory": Memory(api.host_now)}

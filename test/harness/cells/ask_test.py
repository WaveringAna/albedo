"""`transcript.ask`, and the picker `files.ask` shares, over a host that scores
lines.

The defects: a score given to the wrong line once blank lines are skipped, a
failed endpoint that hides or loses the answer, a row numbered with its header,
and an answer that does not say what it left out.
"""

import asyncio
from typing import Any

from albedo_api import HostError, Record
from albedo_passages import answer, stems
from albedo_plugins import transcript


class Host:
    """Three transcript rows, and lines scored by whether they hold `key`."""

    def __init__(self, key: str | None, near: list[list[int]] | None = None) -> None:
        self.key = key
        self.near = near
        self.rows = {
            7: "[tool]\n" + "\n".join(f"line {n}" for n in range(600)),
            9: "[tool]\nshort answer",
        }

    async def __call__(self, method: str, args: dict[str, Any]) -> object:
        if method == "ask.near":
            if self.near is None:
                raise HostError("unavailable", "the embedding model is away")
            return self.near
        if method == "transcript.passages":
            assert args["near"] == (self.near or [])
            return [
                Record(
                    seq=seq,
                    lines=len(lines := text.split("\n")),
                    passages=[Record(line=at, lines=lines[at : at + 40])],
                )
                for seq, text, at in ((7, self.rows[7], 400), (9, self.rows[9], 0))
            ]
        if method == "transcript.read":
            seq, offset, limit = args["seq"], args["offset"], args["limit"]
            text = f"[row #{seq} · now]\n{self.rows[seq]}"
            end = offset + limit
            return Record(
                content=text[offset:end], next_offset=end if end < len(text) else None
            )
        if self.key is None:
            raise HostError("unavailable", "stencil: Stencil answered HTTP 429")
        assert all(line.strip() for line in args["lines"])
        return [1.0 if self.key in line else 0.0 for line in args["lines"]]


def ask(host: Host, question: str, row: int | None = None) -> str:
    transcript._STATE.host = host
    asked = transcript.Transcript().ask(question, row, max_chars=200)
    return str(asyncio.run(asked))


def test_an_answer_is_the_sure_lines_and_what_they_stand_among() -> None:
    lines = ["a", "", "before", "wanted", "after", "", "b"]
    texts = {"other": ["nothing"], "it": lines}
    picked = asyncio.run(answer(Host("wanted"), "which?", "", texts, 200))
    assert picked.kept == {"it": [2, 3, 4]}


def test_a_question_has_words_in_any_alphabet() -> None:
    assert stems("José, “École”") == ["josé", "école"]
    assert stems("你在嗎？我來了") == ["你在嗎", "我來了"]
    assert stems("我用python寫") == ["我用", "python", "寫"]
    assert stems("ПРИВЕТ, мир") == ["привет", "мир"]


def test_a_row_answers_with_its_own_line_numbers() -> None:
    output = ask(Host("line 431"), "which line is it?", 7)
    assert "\n433: line 431\n" in output
    assert "of 601 lines of row 7" in output


def test_a_short_row_comes_back_whole() -> None:
    assert ask(Host(None), "what was said?", 9) == (
        "[tool]\nshort answer\n[that is all of row 9]"
    )


def test_a_match_does_not_lift_the_row_before_it() -> None:
    assert ask(Host("short", near=[[9, 0]]), "short answer?") == (
        "[row 9]\n1: [tool]\n2: short answer\n"
        "[best row first; ask a row by its number for more of it]"
    )


def test_a_passage_keeps_its_place_in_the_row() -> None:
    output = ask(Host("line 431", near=[]), "which line is it?")
    assert output.startswith("[row 7]\n...\n")
    assert "\n433: line 431\n" in output
    assert "\n...\n[best row first" in output


def test_a_failed_endpoint_falls_back_to_words_and_says_so() -> None:
    output = ask(Host(None), "what was the short answer?")
    assert "2: short answer" in output
    assert "[matched by words: stencil: Stencil answered HTTP 429]" in output


def test_words_alone_answer_and_say_so_when_nothing_embeds_the_question() -> None:
    output = ask(Host("short"), "short answer?")
    assert "2: short answer" in output
    assert "[rows found by words alone: the embedding model is away]" in output

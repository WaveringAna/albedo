"""Picks the lines of a pile of texts that answer a question.

`files.ask` runs it over files and `transcript.ask` over transcript rows. The
host's `ask.score` rates the lines; without a profile that can they are matched by
their words."""

import math
import re
from collections import Counter
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass

from albedo_api import Host, HostError

# `albedo_sdk/passages.gleam` counts the same words in the daemon, so a change here
# needs one there. Chinese beside Latin letters is two words, or `我用python寫` would
# not be found by `python`.
WORD = re.compile(r"[A-Za-z\u00c0-\u1fff]+|[\u3040-\ud7ff]+|[0-9]+")
CAMEL = re.compile(r"([a-z])([A-Z])")
SUFFIX = re.compile(r"(?:ing|ed|es|s)$")
COMMON = frozenset({
    "a", "an", "and", "are", "as", "at", "be", "by", "can", "do", "does", "for",
    "from", "how", "i", "in", "is", "it", "its", "of", "on", "or", "that", "the",
    "this", "to", "was", "what", "when", "where", "which", "who", "why", "will",
    "with",
})  # fmt: skip
# A line is worth showing at this share of the best line's score.
SURE = 0.5
AROUND = 6
# What one question sends to the endpoint, in lines this long at most.
POOL_CHARS = 60_000
LINE_CHARS = 600
CHUNK_LINES = 20


@dataclass(frozen=True, slots=True)
class Answer:
    """The line indexes kept of each text, best text first, and why words chose
    them, if they did."""

    kept: dict[str, list[int]]
    note: str


def stems(text: str) -> list[str]:
    words = (w.lower() for w in WORD.findall(CAMEL.sub(r"\1 \2", text)))
    return [SUFFIX.sub("", w) if len(w) > 4 else w for w in words if w not in COMMON]


def asked(question: str, max_chars: int) -> list[str]:
    """The stems of a question, refusing one that has none or a size out of range."""
    words = stems(question)
    if not words:
        raise ValueError("the question needs at least one searchable word")
    if not 200 <= max_chars <= 20_000:
        raise ValueError("200 <= max_chars <= 20000")
    return words


def relevance(documents: Iterable[Counter[str]], question: str) -> list[float]:
    """BM25 of each document's word counts against the question."""
    documents = list(documents)
    wanted = set(stems(question))
    held = [d for d in documents if d]
    mean = sum(d.total() for d in held) / len(held) if held else 1
    spread = Counter(w for d in held for w in wanted & d.keys())
    weight = {
        w: math.log(1 + (len(held) - n + 0.5) / (n + 0.5)) for w, n in spread.items()
    }
    return [
        sum(
            weight[w] * d[w] * 2.2 / (d[w] + 0.3 + 0.9 * d.total() / mean)
            for w in wanted & d.keys()
        )
        for d in documents
    ]


def block(lines: Sequence[str], at: int) -> range:
    """The run of filled lines around `at`, up to `AROUND` each way."""
    first = last = at
    while first > max(0, at - AROUND) and lines[first - 1].strip():
        first -= 1
    while last < min(len(lines) - 1, at + AROUND) and lines[last + 1].strip():
        last += 1
    return range(first, last + 1)


def shortlist(
    texts: Mapping[str, Sequence[str]], question: str
) -> list[tuple[str, int]]:
    """The lines of the chunks that match the question's words best, in order,
    until they fill the pool."""
    chunks = [
        (name, start)
        for name, lines in texts.items()
        for start in range(0, len(lines), CHUNK_LINES)
    ]
    held = [texts[name][start : start + CHUNK_LINES] for name, start in chunks]
    scores = relevance((Counter(stems("\n".join(c))) for c in held), question)
    chosen: list[int] = []
    room = POOL_CHARS
    for i in sorted(range(len(chunks)), key=lambda i: -scores[i]):
        room -= sum(min(len(line), LINE_CHARS) for line in held[i])
        if room < 0 and chosen:
            break
        chosen.append(i)
    return [
        (chunks[i][0], chunks[i][1] + n)
        for i in sorted(chosen)
        for n in range(len(held[i]))
    ]


async def rate(
    host: Host, question: str, source: str, lines: Sequence[str]
) -> tuple[list[float], str]:
    """One score per line, and a note when the endpoint could not give them."""
    note = ""
    said = [line[:LINE_CHARS] for line in lines if line.strip()]
    try:
        scores = await host(
            "ask.score", {"question": question, "source": source, "lines": said}
        )
    except HostError as error:
        scores, note = None, f"matched by words: {error}"
    if not isinstance(scores, list):
        return relevance((Counter(stems(line)) for line in lines), question), note
    rated = iter(scores)
    return [float(next(rated)) if line.strip() else 0.0 for line in lines], ""


async def answer(
    host: Host,
    question: str,
    source: str,
    texts: Mapping[str, Sequence[str]],
    max_chars: int,
) -> Answer:
    """The lines of `texts` that answer `question` best, each with the lines it
    stands among, within `max_chars`."""
    places = shortlist(texts, question)
    return await pick(host, question, source, texts, places, max_chars=max_chars)


async def pick(
    host: Host,
    question: str,
    source: str,
    texts: Mapping[str, Sequence[str]],
    places: Sequence[tuple[str, int]],
    *,
    max_chars: int,
) -> Answer:
    """`answer` from the lines at `places` alone, as text names and indexes."""
    scores, note = await rate(
        host, question, source, [texts[name][n] for name, n in places]
    )
    kept: dict[str, set[int]] = {}
    room = max_chars
    best = max(scores, default=0)
    for i in sorted(range(len(places)), key=lambda i: -scores[i]):
        if scores[i] <= 0 or scores[i] < best * SURE:
            break
        name, at = places[i]
        for wanted in (block(texts[name], at), [at]):
            new = [n for n in wanted if n not in kept.get(name, ())]
            cost = sum(min(len(texts[name][n]), LINE_CHARS) + 8 for n in new)
            if cost <= room:
                kept.setdefault(name, set()).update(new)
                room -= cost
                break
    return Answer({name: sorted(lines) for name, lines in kept.items()}, note)


def shown(lines: Sequence[str], kept: Sequence[int]) -> list[str]:
    """The kept lines, numbered from 1, with a mark where others were left out."""
    rows: list[str] = []
    last = -1
    for n in kept:
        if n > last + 1:
            rows.append("...")
        cut = " [line cut]" if len(lines[n]) > LINE_CHARS else ""
        rows.append(f"{n + 1}: {lines[n][:LINE_CHARS]}{cut}")
        last = n
    if last < len(lines) - 1:
        rows.append("...")
    return rows

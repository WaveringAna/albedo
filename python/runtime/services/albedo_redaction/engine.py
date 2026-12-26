"""Find and replace personal data and secrets in text, on the CPU.

The tagger is egemma-pii-secrets' int8 ONNX model, run by `runner.Runner`. The
rules are the model's vendored trace_rules plus albedo's overlay. Offsets are
code points (Unicode scalars) in Python strings.
"""

import hashlib
import hmac
import os
import re
import secrets
from collections import OrderedDict
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass
from typing import Protocol

from albedo_redaction import overlay, trace_rules
from albedo_redaction.errors import EngineError
from albedo_redaction.runner import Runner
from albedo_redaction.shapes import Found, Message

LABELS = (
    "PERSON",
    "ADDRESS",
    "GOV_ID",
    "EMAIL",
    "FINANCIAL",
    "PHONE",
    "SENSITIVE",
    "DATE_OF_BIRTH",
    "IP_ADDRESS",
    "SECRET_TOKEN",
    "SECRET_PASSWORD",
    "SECRET_CONNECTION",
    "SECRET_PRIVATE_KEY",
)
TAGS = ("O", *(f"{p}-{label}" for label in LABELS for p in "BI"))
CATEGORIES = tuple(label.lower() for label in (*LABELS, "OPAQUE_BLOB"))
# Names the rules in a report. Change it with trace_rules.py or overlay.py.
RULES_VERSION = "egemma-c7-rules@98eba7d5+albedo-overlay.2"

CATEGORY = re.compile(r"[a-z0-9_]{1,64}")
_STOP_L = set(" \t\n\r'\"`=:(<[{,")
_STOP_R = set(" \t\n\r'\"`&,;)]}>")

type Progress = Callable[[int], None]


class Windows(Protocol):
    """What finds a model's spans in a text."""

    def windows(self, text: str, progress: Progress | None = None) -> list[Found]: ...


@dataclass(frozen=True)
class Keep:
    """A range of the input to copy unchanged, such as an exact-match marker."""

    start: int
    end: int
    category: str


@dataclass(frozen=True)
class Span:
    """A range of the output: a marker the engine wrote, or a copied keep."""

    start: int
    end: int
    category: str
    source: str  # "model", "rule" or "keep"


def spans_from(
    tags: Sequence[int], offsets: Sequence[tuple[int, int]], text: str
) -> list[Found]:
    """Character spans of one window's tags, as redact.py at the pinned
    revision joins them: B/I runs, trimmed, secrets widened to the whole token."""
    trimmed = [_trim(span, text) for span in _runs(tags, offsets)]
    out: list[Found] = []
    for span in sorted(
        (s for s in trimmed if s["start"] < s["end"]), key=lambda s: s["start"]
    ):
        wide = _widen(span, text)
        if (
            out
            and _secret(wide)
            and _secret(out[-1])
            and wide["start"] < out[-1]["end"]
        ):
            out[-1]["end"] = max(out[-1]["end"], wide["end"])
        else:
            out.append(wide)
    return out


def _secret(span: Found) -> bool:
    return span["label"].startswith("SECRET_")


def _runs(tags: Sequence[int], offsets: Sequence[tuple[int, int]]) -> list[Found]:
    """The B/I runs of `tags`; an outside tag ends a run."""
    found: list[Found] = []
    current: Found | None = None
    for tag, (a, b) in zip(tags, offsets, strict=False):
        if a == b:
            continue
        prefix, _, label = TAGS[tag].partition("-")
        if not label:
            current = None
        elif (
            current
            and current["label"] == label
            and (prefix == "I" or a <= current["end"] + 1)
        ):
            current["end"] = b
        else:
            current = {"start": a, "end": b, "label": label}
            found.append(current)
    return found


def _trim(span: Found, text: str) -> Found:
    a, b = span["start"], span["end"]
    while a < b and text[a] in " \t\n\r'\"":
        a += 1
    while b > a and text[b - 1] in " \t\n\r'\",;":
        b -= 1
    return {"start": a, "end": b, "label": span["label"]}


def _widen(span: Found, text: str) -> Found:
    """A secret grown to its whole token; any other span as it is."""
    if not _secret(span) or span["label"] == "SECRET_PRIVATE_KEY":
        return span
    a, b = span["start"], span["end"]
    while a > 0 and text[a - 1] not in _STOP_L:
        a -= 1
    while b < len(text) and text[b] not in _STOP_R:
        b += 1
    if b > a and text[b - 1] == "." and (b == len(text) or text[b].isspace()):
        b -= 1
    return {**span, "start": a, "end": b}


def merge(spans: list[Found]) -> list[Found]:
    """Union of overlapping spans; a secret label wins over a PII label, and
    the sources of every span merged in are kept."""
    out: list[Found] = []
    for s in sorted(spans, key=lambda s: (s["start"], -s["end"])):
        if out and s["start"] < out[-1]["end"]:
            top = out[-1]
            top["end"] = max(top["end"], s["end"])
            if s["label"].startswith("SECRET_") and not top["label"].startswith(
                "SECRET_"
            ):
                top["label"] = s["label"]
            top["sources"] |= s["sources"]
            continue
        out.append({**s, "sources": set(s["sources"])})
    return out


class Tagger:
    """The secrets model, as spans of a text."""

    def __init__(self, runner: Runner) -> None:
        self._runner = runner
        # Loads the model, so a bad one fails before the first text.
        self.windows("hello")

    def windows(self, text: str, progress: Progress | None = None) -> list[Found]:
        """Model spans of `text`, from every window through the tail."""
        found: list[Found] = []

        def read(window: Message) -> None:
            found.extend(spans_from(*_tags(window["tokens"]), text))
            if progress:
                progress(window["end"])

        self._runner.tag(text, read)
        return found


def _tags(tokens: list[list[int]]) -> tuple[list[int], list[tuple[int, int]]]:
    """The tag and offsets of each token, with one untagged token in each gap
    the runner's indexes leave, which ends a span there."""
    tags, offsets, following = [], [], 0
    for index, start, end, tag in tokens:
        if index != following:
            tags.append(0)
            offsets.append((start, start + 1))
        tags.append(tag)
        offsets.append((start, end))
        following = index + 1
    return tags, offsets


class Engine:
    """Redacts strings for one export: its markers are numbered across every
    string it sees, so one value keeps one marker for the whole export."""

    def __init__(
        self, tagger: Windows | None, cache_chars: int = 16 * 1024 * 1024
    ) -> None:
        self._tagger = tagger
        self._key = secrets.token_bytes(32)
        self._numbers: dict[bytes, int] = {}
        self._counts: dict[str, int] = {}
        # Repeated strings (a file read twice, a tool result quoted back) are
        # tagged once. Bounded by the characters of the cleaned strings held.
        self._cache: OrderedDict[bytes, tuple[str, tuple[Span, ...]]] = OrderedDict()
        self._cache_chars = cache_chars
        self._cached = 0

    def _digest(self, *parts: str) -> bytes:
        message = b"".join(
            len(data).to_bytes(8, "big") + data
            for data in (part.encode("utf-8", "surrogatepass") for part in parts)
        )
        return hmac.digest(self._key, message, hashlib.sha256)

    def marker(self, category: str, value: str) -> str:
        key = self._digest(category, value)
        number = self._numbers.get(key)
        if number is None:
            number = self._counts.get(category, 0) + 1
            self._counts[category] = number
            self._numbers[key] = number
        return f"[REDACTED:{category}#{number}]"

    def found(self, text: str, progress: Progress | None = None) -> list[Found]:
        """Merged rule and model spans in `text`, after the vendored veto."""
        model = self._tagger.windows if self._tagger else None
        found = []
        if model:
            found += [{**s, "sources": {"model"}} for s in model(text, progress)]
        ruled = trace_rules.rule_spans(text, inner=model) + overlay.spans(text)
        found += [{**s, "sources": {"rule"}} for s in ruled]
        kept = trace_rules.apply_veto(found, text)
        # Unreadable base64 is redacted rather than only listed for review,
        # unless the veto knows it as a public shape, such as an ssh key.
        public = trace_rules.veto_ranges(text)
        for s in trace_rules.opaque_blobs(text):
            covered = sum(
                max(0, min(e, s["end"]) - max(b, s["start"])) for b, e in public
            )
            if covered < 0.8 * (s["end"] - s["start"]):
                kept.append({**s, "sources": {"rule"}})
        return merge(kept)

    def redact(
        self, text: str, keep: Sequence[Keep] = (), progress: Progress | None = None
    ) -> tuple[str, tuple[Span, ...]]:
        """`text` with every finding replaced by its marker and every keep
        range copied, and the spans of both in the output."""
        keep = sorted(keep, key=lambda k: k.start)
        _check(text, keep)
        cache_key = self._digest(
            text, *(f"{k.start}:{k.end}:{k.category}" for k in keep)
        )
        cached = self._cache.get(cache_key)
        if cached is not None:
            self._cache.move_to_end(cache_key)
            return cached
        pieces = []
        for s in self.found(text, progress):
            for a, b in _outside(s["start"], s["end"], keep):
                source = "rule" if "rule" in s["sources"] else "model"
                pieces.append((a, b, s["label"].lower(), source))
        pieces += [(k.start, k.end, k.category, "keep") for k in keep]
        out, spans, position = [], [], 0
        length = 0
        for a, b, category, source in sorted(pieces):
            out.append(text[position:a])
            length += a - position
            value = text[a:b] if source == "keep" else self.marker(category, text[a:b])
            out.append(value)
            spans.append(Span(length, length + len(value), category, source))
            length += len(value)
            position = b
        out.append(text[position:])
        result = ("".join(out), tuple(spans))
        if len(result[0]) <= self._cache_chars // 8:
            self._cache[cache_key] = result
            self._cached += len(result[0])
            while self._cached > self._cache_chars:
                _, (evicted, _) = self._cache.popitem(last=False)
                self._cached -= len(evicted)
        return result


def _check(text: str, keep: Sequence[Keep]) -> None:
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        raise EngineError("invalid_request") from None
    end = 0
    for k in keep:
        if not (end <= k.start < k.end <= len(text)) or not CATEGORY.fullmatch(
            k.category
        ):
            raise EngineError("invalid_request")
        end = k.end


def _outside(start: int, end: int, keep: Sequence[Keep]) -> Iterator[tuple[int, int]]:
    """The parts of [start, end) that no keep range covers."""
    for k in keep:
        if k.end <= start or k.start >= end:
            continue
        if k.start > start:
            yield start, k.start
        start = max(start, k.end)
    if start < end:
        yield start, end


def threads(default: int = 2) -> int:
    """The ONNX thread count from ALBEDO_REDACT_THREADS, at most the CPU count."""
    try:
        wanted = int(os.environ.get("ALBEDO_REDACT_THREADS", default))
    except ValueError:
        wanted = default
    return max(1, min(wanted, os.cpu_count() or 1))

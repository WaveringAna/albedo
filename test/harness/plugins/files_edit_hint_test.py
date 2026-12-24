"""Compare numbered reads and hinted edits with a whole-file model."""

import tempfile
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from albedo_plugins import files

SEPARATORS = [
    "\n",
    "\r",
    "\r\n",
    "\v",
    "\f",
    "\x1c",
    "\x1d",
    "\x1e",
    "\x85",
    "\u2028",
    "\u2029",
]


@contextmanager
def note() -> Generator[tuple[Path, files.Files]]:
    """A path in a fresh directory, not yet written, and the files plugin."""
    with tempfile.TemporaryDirectory() as directory:
        yield Path(directory) / "note", files.Files()


@given(
    st.lists(
        st.sampled_from(
            [s.encode() for s in SEPARATORS]
            + [b"x", "尾".encode(), b"\xff", b"\xe2\x82"]
        ),
        max_size=40,
    ),
    st.integers(1, 12),
)
@settings(max_examples=hypothesis_profiles.cases(100))
def test_read_matches_whole_file_decoding(pieces: list[bytes], chunk: int) -> None:
    with note() as (path, editor):
        data = b"".join(pieces)
        path.write_bytes(data)
        with patch.object(files, "READ_CHUNK_BYTES", chunk):
            actual = editor.read(path)
        lines = data.decode(errors="replace").splitlines()
        if lines:
            assert actual == "\n".join(
                f"{i}: {line}" for i, line in enumerate(lines, 1)
            )
        else:
            assert " | " not in actual


def test_unicode_separator_hint_from_read_selects_last_match() -> None:
    with note() as (path, editor):
        path.write_text("ax\u2028bx\u2029cx")
        editor.edit(path, "x", "y", line_hint=3)
        assert path.read_text() == "ax\u2028bx\u2029cy"


@given(
    st.lists(st.sampled_from(SEPARATORS), min_size=1, max_size=8),
    st.sampled_from(SEPARATORS),
    st.booleans(),
    st.data(),
)
@settings(max_examples=hypothesis_profiles.cases(60))
def test_hint_selects_only_the_occurrence_containing_its_line(
    gaps: list[str], inner: str, multiline: bool, data: st.DataObject
) -> None:
    with note() as (path, editor):
        needle = "x" + inner + "y" if multiline else "x"
        parts = [needle + gap for gap in gaps] + [needle]
        selected = data.draw(st.integers(0, len(gaps)))
        height = 2 if multiline else 1
        hint = selected * height + data.draw(st.integers(1, height))
        original = "".join(parts).encode()
        path.write_bytes(original)
        with pytest.raises(ValueError):
            editor.edit(path, needle, "changed")
        assert path.read_bytes() == original
        editor.edit(path, needle, "changed", line_hint=hint)
        parts[selected] = parts[selected].replace(needle, "changed", 1)
        assert path.read_bytes() == "".join(parts).encode()


def test_batch_edits_commit_together() -> None:
    with note() as (path, editor):
        path.write_text("alpha")
        editor.edit(path, [("alpha", "beta"), ("beta", "gamma")])
        assert path.read_text() == "gamma"
        with pytest.raises(ValueError):
            editor.edit(path, [("gamma", "delta"), ("missing", "x")])
        assert path.read_text() == "gamma"


@pytest.mark.parametrize(
    "options",
    [
        {"start_line": 0},
        {"start_line": 2, "end_line": 1},
        {"limit": 0},
        {"max_chars": 0},
        {"max_chars": 200001},
    ],
)
def test_read_validates_ranges_before_opening(options: dict[str, Any]) -> None:
    with note() as (path, editor), pytest.raises(ValueError):
        editor.read(path, **options)


def test_read_refuses_a_missing_file_and_a_directory() -> None:
    with note() as (path, editor):
        with pytest.raises(FileNotFoundError):
            editor.read(path)
        with pytest.raises(IsADirectoryError):
            editor.read(path.parent)

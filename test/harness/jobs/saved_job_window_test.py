"""A released kernel's saved job output pages the same from disk as from a kernel.

The run routes answer from the saved job book while no kernel is attached
(robot-docs/kernel.md). Their Gleam paging must cut exactly where the kernel's
read_window cuts: a viewer switching between the two may neither lose nor
repeat a byte. E2E reads one job; this pages every boundary through both.
"""

import contextlib
import json
import shutil
import tempfile
from collections.abc import Callable
from pathlib import Path
from typing import Any, Self

import pytest

import albedo_capture
import beams
import subproc
from albedo_capture import PREVIEW, RETAIN, Capture
from albedo_output import JobOutput, read_window


class Ended(JobOutput):
    def __init__(self, capture: Capture) -> None:
        self.capture, self.duration, self.exit_code, self._read = capture, 1.0, 0, False


def erlang_windows(cases: list[dict[str, Any]]) -> list[object]:
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", suffix=".json", delete=False
    ) as file:
        json.dump(cases, file)
    script = (
        f'{{ok, B}} = file:read_file("{file.name}"), '
        "Opt = fun(null) -> none; (V) -> {some, V} end, "
        "Out = [case 'albedo@kernel@execution@job_window':read("
        'Opt(maps:get(<<"spill">>, C)), maps:get(<<"spilled">>, C), '
        'maps:get(<<"seen">>, C), '
        'Opt(case maps:get(<<"tail">>, C) of null -> null; T -> base64:decode(T) end), '
        'Opt(maps:get(<<"offset">>, C)), maps:get(<<"limit">>, C)) of '
        '{ok, {S, E, Text}} -> [S, E, Text]; {error, _} -> <<"lost">> end '
        "|| C <- json:decode(B)], "
        "io:put_chars(json:encode(Out)), halt()."
    )
    result = subproc.run(
        ["erl", "-noshell", "-pa", *beams.ebins(), "-eval", script],
        capture_output=True,
        text=True,
        check=True,
    )
    Path(file.name).unlink()
    return json.loads(result.stdout)


def outcome(read: Callable[[Ended], object], capture: Capture) -> object:
    try:
        return read(Ended(capture))
    except ValueError as error:
        return str(error)


class Spills:
    """A private spill directory for job captures; needs erl."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            if shutil.which("erl") is None:
                pytest.skip("needs erl")
            self.spills = tempfile.mkdtemp(prefix="saved-window-")
            self.stack.callback(shutil.rmtree, self.spills)
            previous = albedo_capture.STATE.spill_dir
            albedo_capture.STATE.spill_dir = self.spills
            self.stack.callback(setattr, albedo_capture.STATE, "spill_dir", previous)
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def revived(
        self, data: bytes, spills: bool = True
    ) -> tuple[Capture, Capture, dict[str, Any]]:
        albedo_capture.STATE.spill_dir = self.spills if spills else None
        capture = Capture("job-" + str(len(data)), "job")
        capture.write_bytes(data)
        capture.end_spill()
        albedo_capture.STATE.spill_dir = self.spills
        saved = capture.persist()
        assert saved is not None
        return capture, Capture.revive(saved), saved

    def compare(self, data: bytes, spills: bool = True) -> None:
        live, revived, saved = self.revived(data, spills)
        seen = live.seen
        requests = []
        for offset in [
            None,
            0,
            1,
            2,
            3,
            5,
            RETAIN - 1,
            RETAIN + 2,
            seen - 7,
            seen - 1,
            seen,
            seen + 9,
        ]:
            if offset is not None and offset < 0:
                continue
            for limit in (4, 5, 7, 1000, PREVIEW):
                requests.append((offset, limit))
        expected = []
        for offset, limit in requests:
            try:
                start, end, text = read_window(revived, offset, limit, finished=True)
                expected.append([start, end, text])
                # A capture still in memory pages identically where it kept the bytes.
                with contextlib.suppress(LookupError):
                    assert read_window(live, offset, limit, finished=True) == (
                        start,
                        end,
                        text,
                    )
            except LookupError:
                expected.append("lost")
        tail = saved["tail"]
        cases = [
            {
                "spill": saved["spill"],
                "spilled": saved["spilled"],
                "seen": saved["seen"],
                "tail": None
                if tail is None
                else __import__("base64").b64encode(tail).decode(),
                "offset": offset,
                "limit": limit,
            }
            for offset, limit in requests
        ]
        assert erlang_windows(cases) == expected
        for n in (1, 3, 100):
            for read in (
                lambda job, n=n: job.tail(n),
                lambda job, n=n: job.tail(lines=n),
                lambda job, n=n: job.head(n),
                lambda job, n=n: job.head(lines=n),
            ):
                assert outcome(read, revived) == outcome(read, live)


def test_text_with_multibyte_characters() -> None:
    with Spills() as case:
        case.compare(("héllo wörld — ✓ 漢字 🙂\n" * 40).encode())


def test_output_that_spilled_past_retention() -> None:
    with Spills() as case:
        case.compare(("é" * (RETAIN // 2 + 3 * PREVIEW) + "漢\n").encode())


def test_output_whose_middle_was_lost() -> None:
    with Spills() as case:
        # Without a spill file only the first RETAIN bytes and the tail survive.
        case.compare(b"x" * RETAIN + "漢".encode() * (PREVIEW // 2), spills=False)


def test_invalid_utf8_is_replaced_the_same_way() -> None:
    with Spills() as case:
        case.compare(
            b"ok \xff\xfe a\xe0\x80b \xed\xa0\x80 c\xf0\x90\x80d "
            b"\xf4\x90 e\xc0\xafz\xe6\xbc"
        )


def test_empty_output() -> None:
    with Spills() as case:
        case.compare(b"")

"""The PTY helper's output credit is opt-in, so mixed versions keep working.

A running daemon keeps its boot-time worker while albedo_pty.py is read from
disk at each terminal start, so after an update an old worker (no credit in
its spec, never grants) can start a new helper. E2E always pairs the current
worker and helper, so only this test sees that pairing.
"""

import json
import os
import select
import struct
import subprocess
import sys
from pathlib import Path
from typing import Any, Self
from unittest import mock

import albedo_pty
import subproc
from wait import Deadline

ROOT = Path(__file__).resolve().parents[3]
HELPER = ROOT / "python/albedo_pty.py"
FLOOD = b"yes PTY_PROTOCOL | head -n 50000; echo DONE_$((1+1))\r"


class Helper:
    """The PTY helper for one ``with`` block, started with ``spec``."""

    def __init__(self, **spec: Any) -> None:
        self.spec = spec
        self.process = subproc.popen(
            [sys.executable, "-u", str(HELPER)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        assert self.process.stdin is not None and self.process.stdout is not None
        self.stdin = self.process.stdin
        self.stdout = self.process.stdout

    def __enter__(self) -> Self:
        try:
            self.send(
                json.dumps({"cwd": "/", "shell": "/bin/sh", **self.spec}).encode()
            )
            assert self.receive(5)[0] == 0
        except BaseException:
            self.stop()
            raise
        return self

    def __exit__(self, *_: object) -> None:
        self.stop()

    def send(self, payload: bytes) -> None:
        self.stdin.write(struct.pack("!I", len(payload)) + payload)
        self.stdin.flush()

    def read(self, size: int, deadline: Deadline) -> bytes | None:
        data = b""
        while len(data) < size:
            left = deadline.remaining()
            if left <= 0 or not select.select([self.stdout], [], [], left)[0]:
                return None
            chunk = os.read(self.stdout.fileno(), size - len(data))
            if not chunk:
                return None
            data += chunk
        return data

    def receive(self, seconds: float) -> Any:
        """The next frame, or None when none arrives in time."""
        deadline = Deadline(seconds)
        header = self.read(4, deadline)
        return header and self.read(struct.unpack("!I", header)[0], deadline)

    def output_frames(self, seconds: float) -> list[bytes]:
        frames: list[bytes] = []
        while (frame := self.receive(seconds)) is not None:
            if frame[0] == 1:
                frames.append(frame[1:])
        return frames

    def stop(self) -> None:
        self.process.kill()
        self.process.wait(5)
        self.stdin.close()
        self.stdout.close()


def test_bulk_reads_share_one_deadline_and_preserve_the_last_bytes() -> None:
    chunk = b"x" * 1024
    with (
        mock.patch.object(albedo_pty, "os") as device,
        mock.patch.object(albedo_pty, "select") as poll,
        mock.patch.object(albedo_pty, "time") as clock,
    ):
        poll.select.return_value = ([3], [], [])
        device.read.side_effect = [b"a", chunk, chunk, chunk, OSError()]
        clock.monotonic.side_effect = [0, 0.0001, 0.0006, 1, 1.0001]
        proc = mock.Mock()
        assert albedo_pty.read_output(3, proc) == b"a"
        clock.monotonic.assert_not_called()
        assert albedo_pty.read_output(3, proc) == chunk * 2
        assert albedo_pty.read_output(3, proc) == chunk


def test_a_spec_without_credit_never_holds_output_back() -> None:
    with Helper() as helper:
        helper.send(b"\x01" + FLOOD)
        output = b""
        deadline = Deadline(20)
        while b"DONE_2" not in output and (left := deadline.remaining()):
            frame = helper.receive(min(5, left))
            assert frame is not None, "output stopped without credit"
            if frame[0] == 1:
                output += frame[1:]
    assert b"DONE_2" in output


def test_a_spec_with_credit_sends_only_what_was_granted() -> None:
    with Helper(credit=2) as helper:
        helper.send(b"\x01" + FLOOD)
        assert len(helper.output_frames(1)) == 2
        helper.send(b"\x05" + struct.pack("!H", 3))
        assert len(helper.output_frames(1)) == 3
        # Grants add up: two before any output is read release both.
        helper.send(b"\x05" + struct.pack("!H", 1))
        helper.send(b"\x05" + struct.pack("!H", 2))
        assert len(helper.output_frames(1)) == 3

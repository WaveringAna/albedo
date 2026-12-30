"""Copy a detached kernel's frames between this process's stdio and its socket.

    albedo_bridge.py start <run_dir> <modules-json>
    albedo_bridge.py attach <run_dir>
    albedo_bridge.py --frame
    albedo_bridge.py promote

`--frame` takes the same arguments from its first stdin frame instead,
`{"bridge": {"argv": [...], "cwd": dir}}`, and starts in `cwd` (exit status 4
when it is no directory): the remote form, so the daemon's ssh command line
never carries a path or the module list. `--frame` with `visit <host>` serves
a visiting kernel on the stdio instead: this process is then the supervisor a
paired companion is on a mesh peer, and the daemon's `promote` reaches it on
the socket the visit published.

The daemon talks to this process as it once talked to the kernel itself, over
4-byte-length-framed stdio, and writes the attach frame first. `start` reads
that frame to learn the kernel's token, starts the albedo_kernel.py beside this
file in its own session (the token travels over the kernel's stdin, never
argv), and waits for its socket; `attach` connects to a kernel that is already
running. Either way this process announces the bundle it runs from, then copies
bytes both ways until
one side closes. Killing it never touches the kernel.

A local daemon starts the kernel itself and connects to its socket, so no
bridge runs beside a local kernel.

Exit status 3 means no kernel is there to attach to, so the daemon can tell a
kernel that is gone from a connection that merely dropped.
"""

import asyncio
import contextlib
import errno
import json
import os
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable
from pathlib import Path

from albedo_layout import ROOT
lazy import albedo_bundle
lazy import albedo_link
lazy import albedo_proc
lazy import albedo_visits

GONE = 3
NO_FOLDER = 4
# A kernel that is still alive gets this long to bind its socket: local startup
# takes ~70 ms, but a remote host's scheduler or disk can be far slower, and a
# kernel that exits fails at once instead.
START_TIMEOUT = 120.0


def connect(run_dir: str) -> socket.socket | None:
    """The kernel's socket, or None when nothing listens there."""
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    previous = Path.cwd()
    try:
        os.chdir(run_dir)
        connection.connect(albedo_link.SOCKET)
    except OSError as error:
        connection.close()
        if error.errno in (errno.ENOENT, errno.ECONNREFUSED, errno.ENOTDIR):
            return None
        raise
    else:
        return connection
    finally:
        os.chdir(previous)


KERNEL = str(ROOT / "albedo_kernel.py")


def record_launch(run_path: Path) -> None:
    # Recovery starts this same interpreter and bridge after daemon
    # upgrades. Record both before the kernel can start owning jobs.
    path = run_path / "bridge-launch"
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as launch:
        launch.write(f"{sys.executable}\n{Path(KERNEL).parent}\n")


def start(
    run_dir: str, modules: str, token: str, *, remote: bool = False
) -> socket.socket:
    run_path = Path(run_dir)
    run_path.mkdir(mode=0o700, exist_ok=True, parents=True)
    if remote:
        record_launch(run_path)
    log_path = run_path / "kernel.log"
    with log_path.open("ab") as log:
        kernel = subprocess.Popen(  # noqa: S603 -- vetted argv list launches kernel interpreter
            [
                albedo_proc.named_python(
                    "kernel", str(run_path.resolve().parent.parent)
                ),
                *(["-E"] if remote else []),
                "-u",
                KERNEL,
                "--run",
                run_dir,
                modules,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=log,
            start_new_session=True,
            close_fds=True,
        )
    assert kernel.stdin is not None
    # A kernel that already exited closed this pipe; the loop below reports it.
    with contextlib.suppress(BrokenPipeError), kernel.stdin:
        kernel.stdin.write(token.encode() + b"\n")
    deadline = time.monotonic() + START_TIMEOUT
    while time.monotonic() < deadline:
        connection = connect(run_dir)
        if connection is not None:
            return connection
        status = kernel.poll()
        if status is not None:
            try:
                with log_path.open(errors="replace") as log:
                    detail = log.read().strip()
            except OSError:
                detail = "no kernel log"
            sys.stderr.write(
                f"albedo_bridge: kernel exited with status {status}: {detail}\n"
            )
            sys.exit(GONE)
        time.sleep(0.02)
    sys.stderr.write(
        f"albedo_bridge: kernel did not start within {START_TIMEOUT:.0f}s "
        f"(see {run_dir}/kernel.log)\n"
    )
    sys.exit(GONE)


def stdin(size: int) -> bytes:
    return os.read(0, size)


def stdout(data: bytes | memoryview) -> int:
    return os.write(1, data)


def pump(source: Callable[[int], bytes], sink: albedo_link.FrameWriter) -> None:
    try:
        while data := source(65536):
            albedo_link.write_all(sink, data)
    except OSError:
        pass
    os._exit(0)


def framed() -> list[str]:
    """The arguments a remote daemon sent as the first frame."""
    first = albedo_link.read_frame(stdin)
    spec = first.get("bridge") if isinstance(first, dict) else None
    argv = spec.get("argv") if isinstance(spec, dict) else None
    if not isinstance(argv, list) or not all(isinstance(a, str) for a in argv):
        sys.exit(2)
    cwd = spec.get("cwd") if isinstance(spec, dict) else None
    if isinstance(cwd, str):
        try:
            os.chdir(cwd)
        except OSError:
            sys.exit(NO_FOLDER)
    return [sys.argv[0], *argv]


def promote() -> None:
    """Carry the daemon's promotion to its supervisor: the visit id, then the
    request, one JSON line each on stdin."""
    handle = sys.stdin.readline(albedo_visits.CHUNK).strip()
    body = json.loads(sys.stdin.readline(albedo_visits.CHUNK))
    try:
        albedo_visits.request("promote", body, None, albedo_visits.control_dial(handle))
    except (OSError, ValueError) as error:
        sys.stderr.write(f"albedo_bridge: promotion refused: {error}\n")
        sys.exit(1)
    print("accepted")


def main(argv: list[str]) -> None:
    remote = argv[1:] == ["--frame"]
    if remote:
        argv = framed()
    mode, run_dir = argv[1], argv[2] if len(argv) > 2 else ""
    if mode == "visit":
        asyncio.run(albedo_visits.supervise(run_dir))
        return
    if mode == "promote":
        promote()
        return
    if mode == "start":
        attach = albedo_link.read_frame(stdin)
        fields = albedo_link.attach_fields(attach)
        if fields is None:
            sys.exit(2)
        _, token = fields
        connection = start(run_dir, argv[3], token, remote=remote)
        first = albedo_link.encode(attach)
    else:
        found = connect(run_dir)
        if found is None:
            sys.exit(GONE)
        connection, first = found, None
    albedo_link.write_frame(
        stdout, albedo_link.encode({"bridge": {"bundle": albedo_bundle.digest()}})
    )
    if first is not None:
        albedo_link.write_frame(connection.send, first)
    threading.Thread(target=pump, args=(stdin, connection.send), daemon=True).start()
    pump(connection.recv, stdout)


if __name__ == "__main__":
    main(sys.argv)

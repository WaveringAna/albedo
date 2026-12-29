"""The daemon runs this supervisor only while this home has enabled the mesh."""

import argparse
import asyncio
import contextlib
import fcntl
import json
import os
import signal
import stat
import sys
from pathlib import Path

# A shipped launcher starts this script by its absolute path, outside a checkout.
if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[3]))

import albedo_layout
from mesh.controller import Controller
from mesh.membership import Peer, machine_name, name, private
from mesh.wire import DOCUMENT, receive

DEFAULT_RELAY = "https://use1-1.relay.n0.iroh.link/"


def _modules() -> list[str]:
    roots = [albedo_layout.ROOT, *albedo_layout.import_roots("bindings")]
    # The hook binding ships as albedo_hook, outside albedo_plugins.
    return ["hook"] + [
        p.stem
        for root in roots
        for p in (root / "albedo_plugins").glob("*")
        if p.stem.isidentifier()
        and (p.suffix == ".py" or (p / "__init__.py").is_file())
    ]


async def _shutdown() -> None:
    loop = asyncio.get_running_loop()
    stopped = asyncio.Event()
    loop.add_signal_handler(signal.SIGTERM, stopped.set)
    loop.add_signal_handler(signal.SIGINT, stopped.set)
    loop.add_reader(0, stopped.set)
    try:
        await stopped.wait()
    finally:
        loop.remove_reader(0)


async def _run(controller: Controller, helper: asyncio.subprocess.Process) -> None:
    listen = controller.listeners.listen
    root = controller.root
    async with contextlib.AsyncExitStack() as stack:
        incoming = await listen(
            root / "incoming.sock", controller.incoming, limit=DOCUMENT
        )
        await stack.enter_async_context(incoming)
        stack.push_async_callback(controller.stop)
        control = await listen(
            root / "control.sock", controller.control, limit=DOCUMENT
        )
        stack.callback(control.close)
        stack.callback(incoming.close)
        async with controller.lock:
            await controller.refresh()
        tasks = [
            asyncio.create_task(helper.wait()),
            asyncio.create_task(_shutdown()),
            asyncio.create_task(controller.sync()),
            asyncio.create_task(controller.replicate()),
            asyncio.create_task(controller.share_boards()),
            asyncio.create_task(controller.recovery.watch()),
        ]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


async def _stop(process: asyncio.subprocess.Process) -> None:
    if process.stdin:
        process.stdin.close()
    try:
        await asyncio.wait_for(process.wait(), 3)
    except TimeoutError:
        with contextlib.suppress(ProcessLookupError):
            process.kill()
        await process.wait()


def _setup(flag: Path) -> dict[str, str]:
    info = flag.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("expected a private mesh flag")
    if stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 4096:
        raise ValueError("invalid mesh flag mode or size")
    setup = json.loads(flag.read_bytes())
    if not isinstance(setup, dict) or not all(
        isinstance(v, str) for v in setup.values()
    ):
        raise ValueError("invalid mesh configuration")
    return setup


async def run(home: Path, binary: str) -> None:
    private(home)
    root = home / "mesh"
    private(root)
    with (root / "supervisor.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        setup = _setup(root / "enabled")
        alias = name(setup.get("name") or machine_name())
        relay = (
            setup.get("relay") or os.environ.get("ALBEDO_IROH_RELAY") or DEFAULT_RELAY
        )
        if not isinstance(relay, str) or not relay:
            raise ValueError("expected a relay origin")
        process = await asyncio.create_subprocess_exec(
            binary,
            "mesh",
            "--state-dir",
            str(root),
            "--relay",
            relay,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        try:
            if process.stdout is None:
                raise RuntimeError("missing iroh control pipe")
            async with asyncio.timeout(25):
                address = await receive(process.stdout)
            local = relay == "local"
            me = Peer.parse({**address, "name": alias}, local=local)
            workspace = Path(setup.get("workspace") or Path.home())
            controller = Controller(home, me, workspace, _modules(), local=local)
            await _run(controller, process)
        finally:
            await _stop(process)


if __name__ == "__main__":
    args = argparse.ArgumentParser()
    args.add_argument("--home", type=Path, required=True)
    args.add_argument("--iroh", required=True)
    options = args.parse_args()
    os.umask(0o077)
    asyncio.run(run(options.home, options.iroh))

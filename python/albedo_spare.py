"""A fresh interpreter waiting for one kernel identity, never reused."""

import importlib
import io
import json
import os
import pathlib
import sys

import albedo_api
import albedo_bundle
import albedo_cells
import albedo_proc

ADOPTION_FRAME_LIMIT = 1024 * 1024


def preload(argv: list[str]) -> list[str]:
    """The plugin modules the daemon passed as the JSON list in `argv`, the
    ones its default sessions declare (`selection.preload_modules`), resolved
    as session loading resolves them; none when it passed none."""
    names = json.loads(argv[0]) if argv else []
    if not isinstance(names, list):
        raise TypeError(f"invalid spare preload list: {argv[0]!r}")
    try:
        return [albedo_api.plugin_module(name) for name in names]
    except ValueError as error:
        raise ValueError(f"invalid spare preload list: {argv[0]!r}") from error


def preimport(modules: list[str]) -> str:
    """Import plugin modules, bare or qualified; returns the bundle digest they
    came from. Only imports them: setup needs the adopting session's host."""
    bundle = albedo_bundle.digest()
    for name in modules:
        importlib.import_module(albedo_api.plugin_module(name))
    return bundle


def main(bundle: str | None = None) -> None:
    """Serve one adoption over stdio. `bundle` is the digest a forked child's
    already imported code came from; adoption refuses a bundle edited since."""
    # The daemon starts this directly; a kernel never shares its session.
    if os.getpgrp() != os.getpid():
        os.setsid()
    if bundle is None:
        bundle = preimport(preload(sys.argv[2:]))
    print(
        json.dumps(
            {
                "ready": bundle,
                "pid": os.getpid(),
                "pgid": os.getpgrp(),
                "leader": albedo_proc.leader_token(os.getpid()),
            }
        ),
        flush=True,
    )
    line = sys.stdin.buffer.readline(ADOPTION_FRAME_LIMIT + 1)
    if not line:
        return
    if len(line) > ADOPTION_FRAME_LIMIT or not line.endswith(b"\n"):
        raise ValueError("invalid spare adoption frame")
    spec = json.loads(line)
    if bundle != albedo_bundle.digest():
        raise ValueError("spare bundle changed before adoption")
    match spec:
        case {
            "cwd": str() as cwd,
            "run_dir": str() as run_dir,
            "modules": str() as modules,
            "token": str() as token,
        }:
            environment = spec.get("environment")
        case _:
            raise ValueError("invalid spare adoption identity")
    if not isinstance(environment, dict) or not all(
        isinstance(key, str) and isinstance(value, str)
        for key, value in environment.items()
    ):
        raise ValueError("invalid spare adoption environment")
    pathlib.Path(run_dir).mkdir(mode=0o700, exist_ok=True, parents=True)
    os.chdir(cwd)
    os.environ.clear()
    os.environ.update(environment)
    # The ordinary detached handshake still reads the secret from stdin.
    sys.stdin = io.TextIOWrapper(io.BytesIO((token + "\n").encode()), encoding="utf-8")
    sys.argv = [sys.argv[0], "--run", run_dir, modules]
    albedo_proc.set_name("kernel")
    albedo_cells.main()


if __name__ == "__main__":
    main()

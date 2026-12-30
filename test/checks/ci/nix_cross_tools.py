#!/usr/bin/env python3
"""Fails when a flake output needs a compiler built for another platform.

nixpkgs' cross package sets (pkgsCross, and pkgsStatic inside them) bring their
own GCC, binutils and rustc. cache.nixos.org does not carry them for every
platform we support, so one use can make `nix run` compile GCC. The change's
author may not notice, because the compilers are already in their store or in
our cache.

This reads the derivations behind every package and development shell of each
supported system. It evaluates the flake and builds nothing, so one machine
checks them all and the result does not depend on what is cached.

Usage: test/checks/ci/nix_cross_tools.py [flake]
"""

import json
import re
import subprocess
import sys
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

import subproc

ROOT = Path(__file__).resolve().parents[3]
OUTPUTS = ("packages", "devShells")
# Store names of toolchains that carry a target triple, such as
# x86_64-unknown-linux-musl-gcc-16.2.0.drv. nixpkgs adds the triple only when a
# tool targets a platform other than the one it runs on.
CROSS_TOOL = re.compile(
    r"^/nix/store/[a-z0-9]{32}-"
    r"((?:aarch64|arm|avr|i[3-6]86|loongarch|mips|powerpc|riscv|s390|wasm|x86_64)\w*"
    r"(?:-\w+){1,4}-(?:binutils|clang|gcc|ghc|go|llvm|rustc)"
    r"(?:-wrapper)?-\d[\d.]*)\.drv$"
)


def nix(argv: Sequence[str]) -> str:
    done = subproc.run(argv, cwd=ROOT, stdout=subprocess.PIPE, text=True)
    if done.returncode:
        raise SystemExit(f"{' '.join(argv[:3])} failed with status {done.returncode}")
    return done.stdout


def derivations(flake: str, output: str) -> dict[str, dict[str, str]]:
    """Each system's output names and their derivation paths."""
    return json.loads(
        nix(
            [
                "nix",
                "eval",
                "--json",
                "--option",
                "allow-import-from-derivation",
                "false",
                f"{flake}#{output}",
                "--apply",
                "builtins.mapAttrs (_: builtins.mapAttrs (_: value: value.drvPath))",
            ]
        )
    )


def cross_tools(paths: Sequence[str]) -> dict[str, str]:
    """Cross tool names and derivations among everything `paths` need."""
    needed = nix(["nix-store", "--query", "--requisites", *paths]).splitlines()
    return {match[1]: path for path in needed if (match := CROSS_TOOL.match(path))}


def main() -> int:
    flake = sys.argv[1] if len(sys.argv) > 1 else "."
    with ThreadPoolExecutor() as pool:
        found = list(pool.map(lambda output: derivations(flake, output), OUTPUTS))
    systems = sorted({system for output in found for system in output})
    if not systems:
        raise SystemExit(f"{flake} has no packages or development shells")

    failed = False
    for system in systems:
        named = {
            f"{output}.{system}.{name}": path
            for output, by_system in zip(OUTPUTS, found, strict=True)
            for name, path in by_system.get(system, {}).items()
        }
        tools = cross_tools(sorted(set(named.values())))
        if not tools:
            print(f"{system}: {len(named)} outputs, no cross-compilers")
            continue
        failed = True
        with ThreadPoolExecutor() as pool:
            uses = pool.map(lambda path: cross_tools([path]), named.values())
            users = [name for name, used in zip(named, uses, strict=True) if used]
        print(f"{system} would build cross-compilers:", file=sys.stderr)
        for tool in sorted(tools):
            print(f"  {tool}", file=sys.stderr)
        print(f"needed by: {', '.join(users)}", file=sys.stderr)
    if failed:
        print(
            "\nInstalling Albedo could compile these from source. Cross-compile with\n"
            "prebuilt tools instead, as nix/packages/render-remote.nix does. To see\n"
            "what pulls one in, run `nix why-depends --derivation` on the output.",
            file=sys.stderr,
        )
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())

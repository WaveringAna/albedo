"""Regenerate checked-in contracts or compare them without writing."""

import argparse
import difflib
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import subproc
from checks.codegen import capabilities, kernel, webhooks

ROOT = Path(__file__).resolve().parents[2]
GENERATORS = {
    "kernel": kernel.outputs,
    "webhooks": webhooks.outputs,
    "capabilities": capabilities.outputs,
}


def formatted(path: Path, source: str) -> str:
    match path.suffix:
        case ".gleam":
            args = ["gleam", "format", "--stdin"]
        case ".py":
            args = ["ruff", "format", "--stdin-filename", str(path), "-"]
        case _:
            return source
    return subproc.check_output(args, input=source, text=True, cwd=ROOT)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check", action="store_true", help="fail on drift without writing"
    )
    parser.add_argument("contract", choices=GENERATORS, nargs="?")
    args = parser.parse_args()
    names = [args.contract] if args.contract else GENERATORS
    # The capability printer builds the app, so its wire sources must
    # already exist when regenerating a checkout from scratch.
    for name in names:
        outputs = GENERATORS[name](ROOT)
        if update(outputs, check=args.check):
            return 1
    return 0


def update(outputs: dict[Path, str], *, check: bool) -> int:
    rendered = {path: formatted(path, text) for path, text in outputs.items()}
    stale = False
    for path, expected in rendered.items():
        current = path.read_bytes() if path.is_file() else b""
        if current == expected.encode():
            continue
        relative = str(path.relative_to(ROOT))
        if check:
            stale = True
            diff = difflib.unified_diff(
                current.decode().splitlines(True),
                expected.splitlines(True),
                fromfile=relative,
                tofile=f"{relative} (generated)",
            )
            sys.stderr.writelines(diff)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(expected.encode())
            print(f"generated {relative}")
    if stale:
        print(
            "run python3 test/checks/generate.py to update the contracts",
            file=sys.stderr,
        )
    return int(stale)


if __name__ == "__main__":
    sys.exit(main())

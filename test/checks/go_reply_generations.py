#!/usr/bin/env python3
"""Requires each generation counter on the TUI's Workspace to fence one reply type.

The Workspace outlives every screen, and a reply whose generation has moved on
is dropped. When two kinds of reply share a counter, work of one kind drops the
other's: a refreshed session list once kept a session the user had just created
from opening. Give each kind its own counter, with its own type, so the compiler
also refuses to mix them. A part's own generation, such as `m.greeting.gen`,
marks that part's lifetime and may fence everything it sends.

A comparison whose message type cannot be read is reported, not skipped. The
sources are gofmt-formatted, so a method ends at the first unindented brace.

Usage: test/checks/go_reply_generations.py [package_dir]
"""

import re
import sys
from collections.abc import Iterator, Mapping
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

_METHOD = re.compile(
    r"^func \((?P<receiver>\w+) \*Workspace\) \w+\((?P<params>[^\n]*)\{\n"
    r"(?P<body>.*?)^\}",
    re.MULTILINE | re.DOTALL,
)
_FENCE = re.compile(r"(?<![\w.])(\w+)\.([\w.]+) (?:!=|==) (\w+)\.([\w.]+)")
_CASE = re.compile(r"^(\t+)case (.+):$|^(\t+)switch (\w+) := .*\.\(type\) \{$", re.M)


def _message_type(name: str, params: str, before: str, indent: int) -> str | None:
    """Name the type `name` has at the end of `before`, or None if unreadable."""
    switched: str | None = None
    found: str | None = None
    depth = 0
    for match in _CASE.finditer(before):
        if match.group(4) is not None:
            if len(match.group(3)) < indent:
                switched, depth, found = match.group(4), len(match.group(3)), None
        elif switched == name and len(match.group(1)) == depth:
            found = match.group(2)
    if switched == name and found is not None:
        return None if "," in found else found
    param = re.search(rf"\b{re.escape(name)} ([\w.*]+)", params)
    return param.group(1) if param else None


def fences(path: str, text: str) -> Iterator[tuple[str, str | None, str]]:
    """Yield (counter, message type, location) for each generation comparison."""
    for method in _METHOD.finditer(text):
        receiver, body = method.group("receiver"), method.group("body")
        for fence in _FENCE.finditer(body):
            name, field, right, counter = fence.groups()
            if name == receiver:
                name, field, counter = right, counter, field
            elif right != receiver:
                continue
            if field != "Gen" or "." in counter:
                continue
            before = body[: fence.start()]
            row = before[before.rfind("\n") + 1 :]
            indent = len(row) - len(row.lstrip("\t"))
            line = text.count("\n", 0, method.start("body") + fence.start()) + 1
            kind = _message_type(name, method.group("params"), before, indent)
            yield counter, kind, f"{path}:{line}"


def violations(sources: Mapping[str, str]) -> list[str]:
    """Report counters that fence several reply types, and unreadable fences."""
    found: list[str] = []
    owners: dict[str, dict[str, str]] = {}
    for path, text in sorted(sources.items()):
        for counter, kind, where in fences(path, text):
            if kind is None:
                found.append(
                    f"{where}: cannot tell which reply type {counter} fences; "
                    f"take the message as a typed parameter"
                )
                continue
            owners.setdefault(counter, {}).setdefault(kind, where)
    for counter, kinds in owners.items():
        if len(kinds) > 1:
            listed = ", ".join(f"{kind} ({where})" for kind, where in kinds.items())
            found.append(
                f"{counter} fences more than one reply type: {listed}. "
                f"Give each its own counter and generation type"
            )
    return found


def main(argv: list[str] | None = None) -> int:
    """Check the Go package that declares Workspace (default: cli/internal/tui)."""
    args = sys.argv[1:] if argv is None else argv
    package = Path(args[0]) if args else ROOT / "cli" / "internal" / "tui"
    sources = {
        path.name: path.read_text(encoding="utf-8")
        for path in package.glob("*.go")
        if not path.name.endswith("_test.go")
    }
    found = violations(sources)
    if not any(True for path, text in sources.items() for _ in fences(path, text)):
        found.append(f"{package}: found no Workspace generation checks to read")
    for report in found:
        print(report, file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())

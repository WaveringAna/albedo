"""Run Vulture with literal mapping keys counted at TypedDict declarations."""

import ast
import sys
from functools import cache
from pathlib import Path

from vulture import Vulture
from vulture.config import make_config
from vulture.utils import ExitCode

# Count cross-module evidence only for the schema its consumer uses.
PYTHON = Path("python").resolve()
BROWSER = PYTHON / "albedo_plugins/browser"
WHITELIST = Path("test/checks/vulture_whitelist.py")
SCHEMA_READERS = {
    PYTHON / "albedo_api.py": {
        "HostMedia": [PYTHON / "runtime/cells/albedo_capture.py"]
    },
    BROWSER / "observation.py": {
        "AXNode": [BROWSER / "capture.py"],
        "Node": [BROWSER / "capture.py", WHITELIST],
        "Observation": [BROWSER / "page.py"],
    },
    PYTHON / "bindings/session/albedo_plugins/commands.py": {
        "CommandSummary": [WHITELIST]
    },
    PYTHON / "runtime/wire/albedo_protocol.py": {
        "Execute": [PYTHON / "runtime/cells/albedo_cells.py", WHITELIST],
        "HostSuccess": [PYTHON / "runtime/cells/albedo_cells.py"],
        "HostFailure": [PYTHON / "runtime/cells/albedo_cells.py"],
        "State": [PYTHON / "runtime/cells/albedo_cells.py"],
        "MirrorState": [PYTHON / "runtime/cells/albedo_cell_invoke.py"],
    },
}


@cache
def module_tree(path: Path) -> ast.Module:
    return ast.parse(path.read_bytes(), filename=str(path))


@cache
def mapping_keys(path: Path) -> set[str]:
    keys: set[str] = set()
    for node in ast.walk(module_tree(path)):
        match node:
            case ast.Subscript(
                value=ast.Name(id="Literal") | ast.Attribute(attr="Literal")
            ):
                continue
            case ast.Subscript(slice=ast.Constant(value=str(key))):
                keys.add(key)
            case ast.Call(
                func=ast.Attribute(attr="get" | "pop" | "setdefault"),
                args=[ast.Constant(value=str(key)), *_],
            ):
                keys.add(key)
            case ast.Dict(keys=items):
                keys.update(
                    key.value
                    for key in items
                    if isinstance(key, ast.Constant) and isinstance(key.value, str)
                )
    return keys


@cache
def used_fields(path: Path) -> set[tuple[int, str]]:
    consumers = SCHEMA_READERS.get(path, {})
    used = set()
    for node in ast.walk(module_tree(path)):
        if not isinstance(node, ast.ClassDef) or not any(
            isinstance(base, ast.Name) and base.id == "TypedDict" for base in node.bases
        ):
            continue
        keys = mapping_keys(path).union(
            *(mapping_keys(reader) for reader in consumers.get(node.name, ()))
        )
        for field in node.body:
            if isinstance(field, ast.AnnAssign) and isinstance(field.target, ast.Name):
                name = field.target.id
                if name in keys:
                    used.add((field.lineno, name))
    return used


def main() -> int:
    config = make_config()
    scanner = Vulture(
        ignore_decorators=config["ignore_decorators"],
        ignore_names=config["ignore_names"],
    )
    scanner.scavenge(config["paths"], exclude=config["exclude"])
    findings = scanner.get_unused_code(min_confidence=config["min_confidence"])
    result = scanner.exit_code
    for item in findings:
        if item.typ == "variable" and (item.first_lineno, item.name) in used_fields(
            item.filename.resolve()
        ):
            continue
        print(item.get_report())
        result = ExitCode.DeadCode
    return result


if __name__ == "__main__":
    sys.exit(main())

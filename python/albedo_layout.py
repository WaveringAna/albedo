"""Resolve the shipped Python tree without changing module or pickle names."""

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def import_roots(under: str, *, namespace: str = "") -> tuple[Path, ...]:
    """Return only installed roots, in deterministic search order."""
    folder = ROOT / under
    if not folder.is_dir():
        return ()
    return tuple(
        root for root in sorted(folder.iterdir()) if (root / namespace).is_dir()
    )


def bundled_modules() -> list[str]:
    """Every Python plugin this bundle holds, for a host with no composition
    of its own: a paired companion, or the staged bundle an ssh command runs."""
    roots = [ROOT, *import_roots("bindings")]
    # The hook binding ships as albedo_hook, outside albedo_plugins.
    return ["hook"] + [
        p.stem
        for root in roots
        for p in (root / "albedo_plugins").glob("*")
        if p.stem.isidentifier()
        and (p.suffix == ".py" or (p / "__init__.py").is_file())
    ]


def add_import_roots(roots: tuple[Path, ...]) -> None:
    """Keep the interpreter's entry directory ahead of the shipped libraries."""
    sys.path[1:1] = [name for root in roots if (name := str(root)) not in sys.path]


RUNTIME_ROOTS = import_roots("runtime")
add_import_roots(RUNTIME_ROOTS)


def enter_workspace() -> None:
    """Expose the workspace after trusted runtime paths once setup is done."""
    sys.path.pop(0)
    installed = {str(root) for root in RUNTIME_ROOTS}
    boundary = max(
        (index + 1 for index, path in enumerate(sys.path) if path in installed),
        default=0,
    )
    sys.path.insert(boundary, "")

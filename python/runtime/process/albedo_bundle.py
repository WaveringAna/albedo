"""Content hash of the packaged python tree.

The remote plugin stages a bundle under this hash, and a detached kernel and
its bridge announce it, so the daemon can tell when a kernel runs older code
than the daemon's own tree.
"""

import hashlib
import os
from pathlib import Path

from albedo_layout import ROOT as ROOT


def digest(root: Path = ROOT) -> str:
    """Hash Python sources and the kernel requirements lock in path order."""
    hasher = hashlib.sha256()
    top = str(root)
    # Every forked kernel hashes the tree, and holding a Path for each file
    # grew its private memory by about 200 KB, so names stay plain strings.
    files: list[str] = []
    for directory, dirs, names in os.walk(top):
        dirs[:] = [d for d in dirs if d != ".venv"]
        files.extend(
            f"{directory}/{n}".removeprefix(f"{top}/")
            for n in names
            if n.endswith(".py")
            or (directory == top and n in {"pyproject.toml", "uv.lock"})
        )
    # By component, as paths sort, so the digest does not depend on this form.
    for name in sorted(files, key=lambda name: name.split("/")):
        hasher.update(name.encode())
        with (root / name).open("rb") as source:
            # Keep the path/contents digest stable while bounding each read.
            while chunk := source.read(64 * 1024):
                hasher.update(chunk)
    return hasher.hexdigest()

"""Generate the capability reference from the SDK's compiled field table."""

from pathlib import Path

import subproc
from checks.codegen import replace_section


def outputs(root: Path) -> dict[Path, str]:
    app = root / "apps/albedo"
    (root / "build").mkdir(exist_ok=True)
    subproc.run(
        ["flock", "../../build/.hex-download.lock", "gleam", "deps", "download"],
        cwd=app,
        check=True,
    )
    output = subproc.check_output(
        ["gleam", "run", "-m", "albedo/manual/capability_reference"], cwd=app, text=True
    )
    _, start, rows = output.partition("<!-- prettier-ignore -->")
    if not start:
        raise ValueError("capability printer emitted no table")
    path = root / "robot-docs/extensions.md"
    text = replace_section(path.read_text(), "capabilities", start + rows)
    return {path: text}

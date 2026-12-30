#!/usr/bin/env python3
"""Verifies that CI's path filters name every directory they should.

Spindle's `paths` can only include, so tests.yml and e2e.yml list every
top-level directory their suites could read. A directory missing from the list
would skip them without a word. This runs in checks.yml, which has no filter.
"""

import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

import subproc

ROOT = Path(__file__).resolve().parents[3]
WORKFLOWS = ROOT / ".tangled/workflows"
FILTERED = ("tests.yml", "e2e.yml")
# The clients and prose no unit or end-to-end suite reads. A workflow still
# names single files in them that one does.
UNREAD = {".agents", ".tangled", "desktop", "robot-docs", "site", "web"}


def tracked() -> list[str]:
    git = subproc.run(
        ["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=False
    )
    if git.returncode == 0:
        return git.stdout.splitlines()
    # A jj workspace without .git.
    return subproc.check_output(
        ["jj", "file", "list"], cwd=ROOT, text=True
    ).splitlines()


def problems(name: str, patterns: list[str], files: list[str]) -> list[str]:
    """What is wrong with the `paths` of the workflow `name`."""
    directories = {path.split("/", 1)[0] for path in files if "/" in path}
    found = [
        f"{name}: add '{directory}/**' to paths, or {directory} to UNREAD in "
        "test/checks/ci/path_filters.py if no suite reads it"
        for directory in sorted(directories - UNREAD)
        if f"{directory}/**" not in patterns
    ]
    if "*" not in patterns:
        found.append(f"{name}: add '*' to paths for the files at the root")
    known = {*files, *(f"{directory}/**" for directory in directories), "*"}
    found += [
        f"{name}: paths names '{pattern}', which matches no tracked file"
        for pattern in patterns
        if pattern not in known
    ]
    return found


def main() -> int:
    files = tracked()
    found: list[str] = []
    for name in FILTERED:
        workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
        for condition in workflow["when"]:
            if condition["event"] != ["manual"]:
                found += problems(name, condition.get("paths", []), files)
    for problem in found:
        print(problem)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())

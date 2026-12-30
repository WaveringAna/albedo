"""A package's tests must read a private home, never the caller's."""

import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import packages


def test_each_package_gets_a_private_home(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(packages, "CACHE", tmp_path / "cache")
    developer = tmp_path / "developer"
    developer.mkdir()
    monkeypatch.setenv("ALBEDO_HOME", str(developer))
    homes: list[Path] = []

    def stub(
        self: packages.Builder,
        plan: packages.Plan,
        wanted: dict[str, str],
        env: dict[str, str],
        log: list[str],
    ) -> tuple[bool, str]:
        home = Path(env["ALBEDO_HOME"])
        assert home != developer
        assert home.is_dir()
        homes.append(home)
        return True, ""

    monkeypatch.setattr(packages.Builder, "locked_attempt", stub)
    builder = packages.Builder("test", "toolchain", time)
    for name in ("albedo_sdk", "albedo_bytes"):
        (tmp_path / name).mkdir()
        project = packages.Project(tmp_path / name, {"name": name}, {"packages": []})
        keys = packages.Keys("toolchain", project, packages.Closure())
        plan = packages.Plan(name, project, packages.Closure(), keys, set())
        assert builder.attempt(plan) == (True, "")
    assert len(set(homes)) == 2 and not any(home.exists() for home in homes)

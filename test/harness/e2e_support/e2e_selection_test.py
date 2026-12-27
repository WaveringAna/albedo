"""Explicitly selected E2E files must keep all their scenarios.

A daemon scenario cannot detect that the local gate omitted it.
"""

import sys
from pathlib import Path
from unittest.mock import patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import e2e_select
import scenario_files

CONFIG = e2e_select.tomllib.loads((e2e_select.E2E / "areas.toml").read_text())
AREAS = CONFIG["areas"]
COMPOSITION_SCENARIOS = CONFIG["extension_composition"]
EXTENSION_SCENARIOS = [
    path
    for path in scenario_files.files()
    if path.relative_to(scenario_files.ROOT).parts[0] == "extensions"
]
HTTP_CONSUMER = "http_consumer_test.py"
HTTP_SMOKE = next(
    name for name in e2e_select.SMOKE if name.startswith(HTTP_CONSUMER + "::")
)


@pytest.mark.parametrize(
    ("pattern", "name"), [(p, n) for p, names in AREAS.items() for n in names]
)
def test_every_mapped_scenario_exists(pattern: str, name: str) -> None:
    # A deleted or moved scenario left in areas.toml selects nothing, so the
    # change it guarded runs no scenario at all.
    assert scenario_files.find(name) is not None, pattern


@pytest.mark.parametrize(
    ("extension", "name"),
    [
        (extension, name)
        for extension, names in COMPOSITION_SCENARIOS.items()
        for name in names
    ],
)
def test_shared_scenarios_are_selected_for_their_extensions(
    extension: str, name: str
) -> None:
    scenario = scenario_files.find(name)
    assert scenario is not None
    assert scenario.is_relative_to(scenario_files.SCENARIOS)
    # Workspace and package changes can leave every scenario token unmatched.
    change = f"extensions/{extension}/package.nix"
    with patch.object(e2e_select, "durations", return_value={name: 200}):
        selected, _ = e2e_select.select([change])
    assert name in selected


def test_some_extension_owns_a_scenario() -> None:
    assert EXTENSION_SCENARIOS


@pytest.mark.parametrize("path", EXTENSION_SCENARIOS, ids=lambda path: path.name)
def test_a_change_inside_an_extension_keeps_its_own_scenarios(path: Path) -> None:
    extension = path.relative_to(scenario_files.ROOT).parts[1]
    change = f"extensions/{extension}/src/albedo_ext_{extension}.gleam"
    with patch.object(e2e_select, "durations", return_value={path.name: 200}):
        selected, _ = e2e_select.select([change])
    assert path.name in selected


def test_a_changed_extension_scenario_selects_itself() -> None:
    path = EXTENSION_SCENARIOS[0]
    selected, _ = e2e_select.select([str(path.relative_to(scenario_files.ROOT))])
    assert path.name in selected


@pytest.mark.parametrize("target", e2e_select.SMOKE)
def test_every_smoke_scenario_exists(target: str) -> None:
    # A renamed or moved scenario left in SMOKE fails only the default local
    # gate, which --full and CI never run.
    path, _, function = target.partition("::")
    found = scenario_files.find(path)
    assert found is not None, path
    assert f"\ndef {function}(" in found.read_text()
    assert e2e_select.node_id(target).endswith(f"{path}::{function}")


@pytest.mark.parametrize("duration", [1, 120])
def test_changed_file_supersedes_its_smoke_scenario_at_any_budget(
    duration: int,
) -> None:
    with patch.object(e2e_select, "durations", return_value={HTTP_CONSUMER: duration}):
        selected, _ = e2e_select.select(["e2e/scenarios/clients/http_consumer_test.py"])
    assert HTTP_CONSUMER in selected
    assert HTTP_SMOKE not in selected


def test_smoke_scenario_charges_only_its_own_duration() -> None:
    optional = "settings_test.py"
    timing = {HTTP_CONSUMER: 200, HTTP_SMOKE: 2, optional: 5}
    with patch.object(e2e_select, "durations", return_value=timing):
        selected, _ = e2e_select.select(["misc/settings.gleam"])
    assert HTTP_SMOKE in selected
    assert optional in selected


def test_durations_read_the_last_junit_run(tmp_path: Path) -> None:
    report = tmp_path / "e2e.xml"
    report.write_text(
        '<testsuites><testsuite name="pytest">'
        '<testcase classname="e2e.http_consumer_test" name="test_a" time="2.5"/>'
        '<testcase classname="e2e.http_consumer_test" name="test_b" time="1.5"/>'
        '<testcase classname="extensions.agents.e2e.agents_test" name="test_c"'
        ' time="4"/>'
        "</testsuite></testsuites>"
    )
    with patch.object(e2e_select, "DURATIONS", report):
        timing = e2e_select.durations()
    assert timing[HTTP_CONSUMER] == pytest.approx(4.0)
    assert timing[f"{HTTP_CONSUMER}::test_b"] == pytest.approx(1.5)
    assert timing["agents_test.py::test_c"] == pytest.approx(4.0)


def test_deleted_test_file_is_not_requested_from_runner() -> None:
    selected, _ = e2e_select.select(["e2e/retired_scenario_test.py"])
    assert "retired_scenario_test.py" not in selected


@pytest.mark.parametrize(
    "path",
    [
        "docs/openapi.yaml",
        "apps/albedo/src/albedo/http/configuration/http_resources.gleam",
        "apps/albedo/src/albedo/http/connections/http_terminals.gleam",
    ],
)
def test_openapi_and_http_routes_select_contract_fuzz(path: str) -> None:
    selected, _ = e2e_select.select([path])
    assert "openapi_fuzz_test.py" in selected

"""Catch frame names that drift between Python and the Gleam driver.

E2E exercises selected frames, not the complete vocabulary. A misspelled frame
in an unvisited handler otherwise survives until that operation runs.
"""

import ast
import re
from pathlib import Path

import albedo_protocol

ROOT = Path(__file__).resolve().parents[3]
PYTHON = ROOT / "python"
NATIVE = ROOT / "apps/albedo/src/albedo/kernel"

# These operations belong to remote.py, not the daemon's port owner.
REMOTE_REQUESTS = {"invoke", "introspect", "release"}
REMOTE_REPLIES = {"invoked", "introspected", "mirror"}
# Count observations are sent and handled but have no protocol TypedDict yet.
UNTYPED_OBSERVATIONS = {"jobs"}


def strings(node: ast.AST) -> set[str]:
    return {
        child.value
        for child in ast.walk(node)
        if isinstance(child, ast.Constant) and isinstance(child.value, str)
    }


def type_fields(tree: ast.AST) -> list[ast.expr]:
    fields = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Dict):
            continue
        fields.extend(
            value
            for key, value in zip(node.keys, node.values, strict=True)
            if isinstance(key, ast.Constant) and key.value == "type"
        )
    return fields


def _class_type_strings(node: ast.ClassDef) -> set[str] | None:
    for field in node.body:
        if (
            isinstance(field, ast.AnnAssign)
            and isinstance(field.target, ast.Name)
            and field.target.id == "type"
        ):
            return strings(field.annotation)
    return None


def typed_frames() -> tuple[set[str], set[str]]:
    tree = ast.parse((PYTHON / "runtime/wire/albedo_protocol.py").read_text())
    frames: dict[str, set[str]] = {}
    aliases: dict[str, ast.AST] = {}
    for node in tree.body:
        if isinstance(node, ast.ClassDef):
            found = _class_type_strings(node)
            if found is not None:
                frames[node.name] = found
        elif isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name):
            name = node.targets[0].id
            aliases[name] = node.value
            # Invoke uses functional TypedDict syntax because `await` is a field.
            if isinstance(node.value, ast.Call):
                frames[name] = set().union(
                    *(strings(value) for value in type_fields(node.value))
                )

    def members(name: str) -> set[str]:
        return set().union(
            *(
                frames[child.id]
                for child in ast.walk(aliases[name])
                if isinstance(child, ast.Name)
            )
        )

    return members("Incoming"), members("RemoteMessage")


def daemon_frames() -> tuple[set[str], set[str]]:
    driver = "\n".join(
        (NATIVE / path).read_text() for path in ("driver.gleam", "driver/owner.gleam")
    )
    driver = re.sub(r"//[^\n]*", "", driver)
    consumed = set(re.findall(r'frame_type\(\w+\) == "([a-z_]+)"', driver))
    # The kind a frame-handling case arm matches: `"job", Some(id) ->`.
    consumed |= set(
        re.findall(r'^\s*\|?\s*"([a-z_]+)"(?:, (?:Some\(|_)| ->)', driver, re.M)
    )
    frame = (NATIVE / "protocol/frame.gleam").read_text()
    # frame.kind reads every kind the driver handles; ask_name names its asks.
    consumed |= set(re.findall(r'Some\("([a-z_]+)"\) ->', frame))
    # wire.encode writes every frame the daemon sends.
    wire = (NATIVE / "protocol/wire.gleam").read_text()
    produced = set(re.findall(r'#\("type", json.string\("([a-z_]+)"\)\)', wire))
    produced |= set(re.findall(r'\btyped\(\s*"([a-z_]+)"', wire))
    produced |= set(re.findall(r'^\s*\w+ -> "([a-z_]+)"$', frame, re.M))
    produced |= set(re.findall(r'\\"type\\":\\"([a-z_]+)\\"', wire))
    return produced, consumed


def python_frame_literals() -> set[str]:
    kinds: set[str] = set()
    for path in (
        "runtime/cells/albedo_cells.py",
        "runtime/process/albedo_link.py",
        "bindings/execution/albedo_plugins/run.py",
        "bindings/execution/albedo_plugins/remote.py",
    ):
        tree = ast.parse((PYTHON / path).read_text())
        kinds |= {
            value.value
            for value in type_fields(tree)
            if isinstance(value, ast.Constant) and isinstance(value.value, str)
        }
    return kinds


def test_daemon_requests_have_python_types() -> None:
    incoming, _ = typed_frames()
    produced, _ = daemon_frames()
    assert incoming - REMOTE_REQUESTS == produced
    remote = (PYTHON / "bindings/execution/albedo_plugins/remote.py").read_text()
    for kind in REMOTE_REQUESTS:
        assert re.search(rf'"type": "{kind}"', remote)


def test_python_request_handlers_match_types() -> None:
    incoming, _ = typed_frames()
    tree = ast.parse((PYTHON / "runtime/cells/albedo_cells.py").read_text())
    handled: set[str] = set()
    for node in ast.walk(tree):
        match node:
            case ast.Compare(
                left=ast.Subscript(
                    value=ast.Name(id="message"), slice=ast.Constant(value="type")
                ),
                comparators=comparators,
            ):
                for value in comparators:
                    handled |= strings(value)
    assert handled == incoming
    # The parsers select a frame's shape by its wire discriminator.
    _, outgoing = typed_frames()
    assert set(albedo_protocol._INCOMING) == incoming
    assert set(albedo_protocol._REMOTE) == outgoing


def test_daemon_consumers_have_python_types() -> None:
    _, outgoing = typed_frames()
    _, consumed = daemon_frames()
    assert consumed - outgoing == UNTYPED_OBSERVATIONS
    assert outgoing - consumed == REMOTE_REPLIES
    remote = (PYTHON / "bindings/execution/albedo_plugins/remote.py").read_text()
    for kind in REMOTE_REPLIES:
        assert re.search(rf'frame\["type"\] == "{kind}"', remote)


def test_frame_literals_have_types_and_counterparts() -> None:
    incoming, outgoing = typed_frames()
    produced, consumed = daemon_frames()
    literals = python_frame_literals()
    assert literals - incoming - outgoing == UNTYPED_OBSERVATIONS
    assert literals | produced == incoming | outgoing | UNTYPED_OBSERVATIONS
    # Job view replies copy the request's type instead of using a literal,
    # and remote.py sends its own `job_list` to the remote kernel.
    job_views = {"job_list", "job_read"}
    assert (
        ((literals - incoming - REMOTE_REPLIES) | (literals & outgoing & incoming))
        - job_views
    ) == consumed - job_views

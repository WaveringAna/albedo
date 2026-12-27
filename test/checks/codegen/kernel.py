"""Generate the daemon's frame constructors and encoders from the kernel reader."""

import runpy
from pathlib import Path
from typing import Literal, get_args, get_origin, get_type_hints

from checks.codegen import replace_section

_REQUESTS = ("execute", "shutdown", "job_stop", "event", "snapshot", "restore")
_QUESTIONS = ("hook_scope", "job_list", "job_read", "cell_claim")
_HANDWRITTEN = {"reply", "interrupt"}
_REMOTE = {"invoke", "introspect", "release"}

_CODECS: dict[object, tuple[str, str]] = {
    str: ("String", "json.string({})"),
    int: ("Int", "json.int({})"),
    bool: ("Bool", "json.bool({})"),
    list[str]: ("List(String)", "json.array({}, json.string)"),
    str | None: ("Option(String)", "json.nullable({}, json.string)"),
    float | None: ("Option(Float)", "json.nullable({}, json.float)"),
    list[str] | None: (
        "Option(List(String))",
        "json.nullable({}, json.array(_, json.string))",
    ),
    dict[str, object]: ("json.Json", "{}"),
}


def _incoming(root: Path) -> dict[str, type]:
    protocol = runpy.run_path(str(root / "python/runtime/wire/albedo_protocol.py"))
    frames = {}
    for shape in get_args(protocol["Incoming"]):
        kind = shape.__annotations__["type"]
        if get_origin(kind) is not Literal:
            raise ValueError(f"{shape.__name__}.type must be a Literal")
        for tag in get_args(kind):
            if tag in frames:
                raise ValueError(f"duplicate incoming frame: {tag}")
            frames[tag] = shape
    expected = {*_REQUESTS, *_QUESTIONS, *_HANDWRITTEN, *_REMOTE}
    if changed := frames.keys() ^ expected:
        raise ValueError(f"update kernel frame selection: {sorted(changed)}")
    return frames


def _pair(name: str, encode: str, source: str, omitted: frozenset[str]) -> str:
    value = f"{source}.{name}"
    if name in omitted:
        pair = f'#("{name}", {encode.format("v")})'
        return f"option.map({value}, fn(v) {{ {pair} }})"
    pair = f'#("{name}", {encode.format(value)})'
    return f"Some({pair})" if omitted else pair


def _fields(tag: str, shape: type) -> tuple[dict[str, object], frozenset[str]]:
    fields = get_type_hints(shape)
    del fields["type"]
    # The daemon supplies all execute settings even when the reader has defaults.
    optional: frozenset[str] = vars(shape)["__optional_keys__"]
    omitted = optional if tag != "execute" else frozenset()
    if tag == "snapshot":
        # State covers both directions. Only restore reads the originals archive.
        if "originals" not in omitted:
            raise ValueError("snapshot requires State.originals to be optional")
        omitted -= {"originals"}
        del fields["originals"]
    if tag == "execute":
        # The reader tolerates any hint, but the writer only sends literal true.
        if (
            "cell_metrics_v1" not in optional
            or fields.pop("cell_metrics_v1") is not object
        ):
            raise ValueError("execute requires an optional cell_metrics_v1 hint")
        # Keep the positional constructor and JSON order used by the daemon.
        fields["snapshots"] = fields.pop("snapshots")
        fields["cell_metrics"] = bool
        fields["timeout_ms"] = fields.pop("timeout_ms")
    if tag == "shutdown":
        if fields:
            raise ValueError("shutdown must be fieldless")
    elif fields.get("id") is not str or "id" in optional:
        raise ValueError(f"expected {tag}.id: str")
    if tag in _QUESTIONS:
        del fields["id"]  # Ask carries the id.
    return fields, omitted


def _variant(tag: str, shape: type) -> tuple[str, str]:
    variant = tag.title().replace("_", "")
    fields, omitted = _fields(tag, shape)
    params = []
    for name, hint in fields.items():
        if hint not in _CODECS:
            raise TypeError(f"no Gleam codec for {tag}.{name}: {hint}")
        gleam, _ = _CODECS[hint]
        if name in omitted:
            gleam = f"Option({gleam})"
        params.append(f"{name}: {gleam}")
    declaration = f"{variant}({', '.join(params)})" if params else variant
    pattern = f"{variant}(..)" if params else variant
    if tag == "execute":
        del fields["cell_metrics"]  # Appended only on opt-in below.
    if tag == "job_read":
        # The wire puts offset first. The constructor takes job first.
        fields = {"offset": fields.pop("offset"), **fields}
    source = "question" if tag in _QUESTIONS else "frame"
    pairs = [
        _pair(name, _CODECS[hint][1], source, omitted)
        for name, hint in fields.items()
        if name != "id"
    ]
    if tag == "execute":
        pairs.append(
            "..case frame.cell_metrics { "
            'True -> [#("cell_metrics_v1", json.bool(True))] False -> [] }'
        )
    body = f"[{', '.join(pairs)}]"
    if omitted:
        body = f"option.values({body})"
    if tag == "shutdown":
        body = f'json.object([#("type", json.string("{tag}"))]) |> json.to_string'
    elif tag not in _QUESTIONS:
        body = f'typed("{tag}", frame.id, {body})'
    return declaration, f"{pattern} -> {body}"


def outputs(root: Path) -> dict[Path, str]:
    path = root / "apps/albedo/src/albedo/kernel/protocol/wire.gleam"
    text = path.read_text()
    incoming = _incoming(root)
    for group, tags in [("requests", _REQUESTS), ("questions", _QUESTIONS)]:
        variants = [_variant(tag, incoming[tag]) for tag in tags]
        declarations, branches = zip(*variants, strict=True)
        text = replace_section(
            text, group, "\n".join(f"  {line}" for line in declarations)
        )
        text = replace_section(
            text, f"encode {group}", "\n".join(f"    {line}" for line in branches)
        )
    return {path: text}

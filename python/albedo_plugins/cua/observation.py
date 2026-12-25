"""Observation record inspection, element matching, and text rendering for CUA."""

import json
from collections.abc import Mapping
from typing import Any, TypedDict, Unpack

from albedo_api import Record
from albedo_api import nested_record as _record
from albedo_plugins.cua_context import CuaError


class ElementQuery(TypedDict, total=False, extra_items=object):
    role: str | None
    label: str | None
    name: str | None
    text: str | None
    value: str | None
    enabled: bool | None
    selected: bool | None
    exact: bool


type Arguments = dict[str, Any]  # noqa: AL021  # the locals() of a binding method


def call_args(scope: Arguments, varkw: str = "options") -> Arguments:
    """A method's arguments, from its `locals()`, as keywords without `self`.
    Call it before the method sets any other local, or that is passed on too."""
    args = {key: value for key, value in scope.items() if key not in ("self", varkw)}
    return args | scope.get(varkw, {})


def as_record(raw: Mapping[str, object]) -> Record:
    rec = _record(raw)
    return rec if isinstance(rec, Record) else Record(raw)


def as_observation(raw: Mapping[str, object]) -> Observation:
    rec = _record(raw)
    return Observation(rec if isinstance(rec, dict) else {})


class Observation(Record):
    """A window or desktop snapshot record with `.render()`, `.find()`, and
    `.one()` helpers."""

    def render(self, *, max_chars: int = 8000) -> str:
        return render(self, max_chars=max_chars)

    def find(
        self,
        *,
        role: str | None = None,
        label: str | None = None,
        name: str | None = None,
        text: str | None = None,
        value: str | None = None,
        enabled: bool | None = None,
        selected: bool | None = None,
        exact: bool = True,
        **fields: object,
    ) -> list[Record]:
        return find(self, **call_args(locals(), "fields"))

    def one(self, **query: Unpack[ElementQuery]) -> Record:
        return one(self, **query)


def text_matches(actual: str, expected: str | None, *, exact: bool) -> bool:
    if expected is None:
        return True
    if exact:
        return actual == expected
    return expected.lower() in actual.lower()


def _element_matches(
    node: Record,
    *,
    role: str | None,
    wanted_label: str | None,
    text: str | None,
    value: str | None,
    enabled: bool | None,
    selected: bool | None,
    exact: bool,
    fields: dict[str, object],
) -> bool:
    if role is not None and node.get("role") != role:
        return False
    if enabled is not None and node.get("enabled") != enabled:
        return False
    if selected is not None and node.get("selected") != selected:
        return False
    node_label = str(node.get("label") or "")
    node_value = str(node.get("value") or "")
    if not (
        text_matches(node_label, wanted_label, exact=exact)
        and text_matches(node_value, value, exact=exact)
    ):
        return False
    if text is not None:
        needle = text.lower()
        if needle not in node_label.lower() and needle not in node_value.lower():
            return False
    return all(node.get(k) == v for k, v in fields.items())


def find(
    observation: Mapping[str, object],
    *,
    role: str | None = None,
    label: str | None = None,
    name: str | None = None,
    text: str | None = None,
    value: str | None = None,
    enabled: bool | None = None,
    selected: bool | None = None,
    exact: bool = True,
    **fields: object,
) -> list[Record]:
    """Filter `observation.elements` by role, label/name, text substring,
    value, or state."""
    elements = observation.get("elements")
    if not isinstance(elements, list):
        raise TypeError(
            "observation has no elements list; call cua.observe(window) first"
        )
    wanted_label = label if label is not None else name
    matches: list[Record] = []
    for raw in elements:
        if not isinstance(raw, dict):
            continue
        node = raw if isinstance(raw, Record) else as_record(raw)
        if _element_matches(
            node,
            role=role,
            wanted_label=wanted_label,
            text=text,
            value=value,
            enabled=enabled,
            selected=selected,
            exact=exact,
            fields=fields,
        ):
            matches.append(node)
    return matches


def one(observation: Mapping[str, object], **query: Unpack[ElementQuery]) -> Record:
    """Return the single matching element from `observation`, or raise CuaError."""
    matches = find(observation, **query)
    if len(matches) != 1:
        raise CuaError(
            f"expected 1 matching element, found {len(matches)}",
            code="selection_error",
            query=query,
            matches=[
                {
                    "element_token": item.get("element_token"),
                    "role": item.get("role"),
                    "label": item.get("label"),
                    "value": item.get("value"),
                }
                for item in matches[:10]
            ],
        )
    return matches[0]


def _render_header(observation: Mapping[str, object]) -> str:
    header_parts: list[str] = []
    if observation.get("snapshot_id"):
        header_parts.append(f"Snapshot {observation['snapshot_id']}")
    if observation.get("app_name"):
        header_parts.append(str(observation["app_name"]))
    if observation.get("window_title"):
        header_parts.append(
            json.dumps(str(observation["window_title"]), ensure_ascii=False)
        )
    if observation.get("pid") and observation.get("window_id"):
        header_parts.append(
            f"pid={observation['pid']} window_id={observation['window_id']}"
        )
    elif observation.get("screenshot_width") and observation.get("screenshot_height"):
        header_parts.append(
            f"{observation['screenshot_width']}x{observation['screenshot_height']}"
        )
    return " | ".join(header_parts) if header_parts else "Observation"


def _render_element(item: Mapping[str, object]) -> str:
    raw_depth = item.get("depth")
    depth = raw_depth if isinstance(raw_depth, int) else 0
    token = item.get("element_token") or "-"
    role = item.get("role") or "element"
    label = item.get("label")
    line = f"{'  ' * min(depth, 6)}[{token}] {role}"
    if label is not None and label != "":
        line += f" {json.dumps(str(label), ensure_ascii=False)}"
    for attr in ("value", "enabled", "selected"):
        if item.get(attr) is not None and item.get(attr) != "":
            line += f" {attr}={json.dumps(item[attr], ensure_ascii=False)}"
    frame = item.get("screenshot_frame") or item.get("frame")
    if isinstance(frame, dict) and {"x", "y", "w", "h"} <= set(frame):
        line += f" @({frame['x']:g},{frame['y']:g} {frame['w']:g}x{frame['h']:g})"
    return line


def render(observation: Mapping[str, object], *, max_chars: int = 8000) -> str:
    """Format a window or desktop observation as a bounded, human-readable tree."""
    if max_chars < 128:
        raise ValueError("max_chars must be at least 128")
    lines = [_render_header(observation)]
    if observation.get("degraded"):
        lines.append(f"DEGRADED: {observation.get('degraded_reason') or 'unknown'}")
    if observation.get("truncated"):
        truncation = (
            observation.get("truncation_hint")
            or observation.get("truncation_reason")
            or "true"
        )
        lines.append(f"TRUNCATED: {truncation}")
    for key in ("dialogs", "popups"):
        items = observation.get(key)
        if isinstance(items, list) and items:
            lines.append(f"{key.upper()}: {json.dumps(items, ensure_ascii=False)}")
    elements = observation.get("elements")
    if isinstance(elements, list) and elements:
        lines.extend(
            _render_element(item) for item in elements if isinstance(item, dict)
        )
    elif (
        isinstance(tree_markdown := observation.get("tree_markdown"), str)
        and tree_markdown.strip()
    ):
        lines.append(tree_markdown.strip())
    text = "\n".join(lines)
    if len(text) <= max_chars:
        return text
    suffix = "\n[RENDER TRUNCATED; structured observation is unchanged]"
    return text[: max_chars - len(suffix)] + suffix

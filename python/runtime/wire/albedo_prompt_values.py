"""Prompt values shared by the agents and persona bindings."""

import json
from dataclasses import dataclass

PROMPT_METADATA_LIMIT = 8192


@dataclass(frozen=True)
class PromptSource:
    """Descriptive provenance only; never a lookup or authorization token."""

    name: str
    path: str
    workspace: str | None = None
    id: str | None = None
    revision: int | None = None

    def __post_init__(self) -> None:
        if not isinstance(self.name, str) or not isinstance(self.path, str):
            raise TypeError("prompt source name and path must be strings")
        if self.workspace is not None and not isinstance(self.workspace, str):
            raise TypeError("prompt source workspace must be str or None")
        if self.id is not None and not isinstance(self.id, str):
            raise TypeError("prompt source id must be str or None")
        if self.revision is not None and type(self.revision) is not int:
            raise TypeError("prompt source revision must be int or None")

    def encode(self) -> dict[str, object]:
        return {
            "name": self.name,
            "path": self.path,
            "workspace": self.workspace,
            "id": self.id,
            "revision": self.revision,
        }


@dataclass(frozen=True)
class CompactionPolicy:
    mode: str
    instructions: str

    def __post_init__(self) -> None:
        if not isinstance(self.mode, str) or not isinstance(self.instructions, str):
            raise TypeError("compaction mode and instructions must be strings")

    def encode(self) -> dict[str, str]:
        return {"mode": self.mode, "instructions": self.instructions}


@dataclass(frozen=True)
class PromptSet:
    """An immutable system prompt and/or compaction policy with provenance."""

    system: str | None = None
    compaction: CompactionPolicy | None = None
    sources: tuple[PromptSource, ...] = ()

    def __post_init__(self) -> None:
        if not isinstance(self.sources, (list, tuple)):
            raise TypeError("sources must be a list or tuple of PromptSource values")
        object.__setattr__(self, "sources", tuple(self.sources))
        _validate(self)

    def encode(self) -> dict[str, object]:
        return {
            "system": self.system,
            "compaction": self.compaction.encode() if self.compaction else None,
            "sources": [source.encode() for source in self.sources],
        }

    def metadata(self) -> dict[str, object]:
        return {
            "has_system": bool(self.system and self.system.strip()),
            "has_compaction": self.compaction is not None,
            "sources": [source.encode() for source in self.sources],
        }


PromptLike = str | PromptSet


def normalize(value: PromptLike) -> PromptSet:
    """Normalize a literal string without looking up provenance or catalogs."""
    if isinstance(value, str):
        return PromptSet(system=value)
    if not isinstance(value, PromptSet):
        raise TypeError("prompts must be a str or PromptSet")
    _validate(value)
    return value


def _validate_compaction(compaction: CompactionPolicy) -> None:
    if not isinstance(compaction.mode, str) or not isinstance(
        compaction.instructions, str
    ):
        raise TypeError("compaction mode and instructions must be strings")
    if compaction.mode not in ("augment", "replace_system"):
        raise ValueError("compaction mode must be augment or replace_system")
    if (
        not compaction.instructions.strip()
        or len(compaction.instructions.encode("utf-8")) > 32768
    ):
        raise ValueError(
            "compaction instructions must be non-blank and at most 32768 UTF-8 bytes"
        )


def _validate_source(source: object) -> None:
    if not isinstance(source, PromptSource):
        raise TypeError("sources must contain PromptSource values")
    for key, item, limit, optional in (
        ("name", source.name, 128, False),
        ("path", source.path, 4096, False),
        ("workspace", source.workspace, 4096, True),
        ("id", source.id, 64, True),
    ):
        if item is None and optional:
            continue
        if not isinstance(item, str):
            raise TypeError(f"source {key} must be a string")
        if len(item.encode()) > limit or any(
            ord(c) < 32 or ord(c) == 127 for c in item
        ):
            raise ValueError(
                f"source {key} exceeds its metadata limit or contains controls"
            )
    if source.revision is not None and (
        type(source.revision) is not int or source.revision <= 0
    ):
        raise ValueError("source revision must be a positive integer")


def _validate_system(system: object) -> None:
    if system is None:
        return
    if not isinstance(system, str):
        raise TypeError("system prompt must be str or None")
    if not system.strip():
        raise ValueError("system prompt must be non-blank")
    if len(system.encode("utf-8")) > 1_048_576:
        raise ValueError("system prompt is at most 1 MiB UTF-8")


def _validate_encoded_size(value: PromptSet) -> None:
    metadata = json.dumps(
        value.metadata(), ensure_ascii=False, separators=(",", ":")
    ).encode("utf-8")
    if len(metadata) > PROMPT_METADATA_LIMIT:
        raise ValueError("encoded prompt metadata exceeds 8192 bytes")
    encoded = json.dumps(value.encode(), ensure_ascii=False, separators=(",", ":"))
    if len(encoded.encode("utf-8")) > 1_048_576:
        raise ValueError("encoded prompts must be at most 1 MiB")


def _validate(value: PromptSet) -> None:
    _validate_system(value.system)
    if value.compaction is not None and not isinstance(
        value.compaction, CompactionPolicy
    ):
        raise TypeError("compaction must be a CompactionPolicy or None")
    if value.system is None and value.compaction is None:
        raise ValueError("prompts must contain a system prompt or compaction policy")
    if value.compaction is not None:
        _validate_compaction(value.compaction)
    if len(value.sources) > 32:
        raise ValueError("prompts have at most 32 sources")
    for source in value.sources:
        _validate_source(source)
    _validate_encoded_size(value)


def _merge_compaction(
    policy: CompactionPolicy | None, incoming: CompactionPolicy | None
) -> CompactionPolicy | None:
    if incoming is None:
        return policy
    if policy is not None:
        raise ValueError("compose accepts at most one compaction policy")
    return incoming


def _append_system(pieces: list[str], system: str | None, system_bytes: int) -> int:
    if not system:
        return system_bytes
    separator_bytes = 2 if pieces else 0
    system_bytes += len(system.encode("utf-8")) + separator_bytes
    if system_bytes > 1_048_576:
        raise ValueError("system prompt is at most 1 MiB UTF-8")
    pieces.append(system)
    return system_bytes


def compose(*values: PromptLike) -> PromptSet:
    """Combine prompt strings/sets; merged source provenance is descriptive
    and derived."""
    pieces: list[str] = []
    sources: list[PromptSource] = []
    policy: CompactionPolicy | None = None
    system_bytes = 0

    for raw in values:
        item = normalize(raw)
        if len(sources) + len(item.sources) > 32:
            raise ValueError("prompts have at most 32 sources")
        sources.extend(item.sources)
        policy = _merge_compaction(policy, item.compaction)
        system_bytes = _append_system(pieces, item.system, system_bytes)

    derived = tuple(PromptSource(s.name, s.path, s.workspace) for s in sources)
    return PromptSet(
        "\n\n".join(pieces) if pieces else None,
        policy,
        derived,
    )


def decode(raw: object, label: str) -> PromptSet:
    """A prompt set as a host route returns it; the values check their fields."""
    if not isinstance(raw, dict):
        raise TypeError(f"expected dict for {label}, got {type(raw).__name__}")
    sources, policy = raw.get("sources", []), raw.get("compaction")
    if not isinstance(sources, list) or not all(isinstance(s, dict) for s in sources):
        raise TypeError(f"{label} sources must be a list of dicts")
    if policy and not isinstance(policy, dict):
        raise TypeError(f"{label} compaction must be a dict")
    return PromptSet(
        system=raw.get("system"),
        compaction=CompactionPolicy(policy["mode"], policy["instructions"])
        if policy
        else None,
        sources=tuple(
            PromptSource(
                s["name"], s["path"], s.get("workspace"), s.get("id"), s.get("revision")
            )
            for s in sources
        ),
    )

"""Recovery directories contain only canonical session identifiers."""

from uuid import UUID


def session_id(value: object) -> str:
    if not isinstance(value, str) or len(value) != 36 or str(UUID(value)) != value:
        raise ValueError("expected a canonical session UUID")
    return value

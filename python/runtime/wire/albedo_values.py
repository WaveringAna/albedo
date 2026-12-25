"""Values crossing a kernel connection; process and reference ownership stay
with callers."""

import base64
import contextlib
import dataclasses
import importlib
import math

import albedo_api


class InvalidValue(ValueError):
    """A peer supplied an invalid encoded value."""


class Unencodable(Exception):
    """The value cannot cross the connection; it stays a live remote reference."""


def _encode_dict(value: dict[object, object], depth: int) -> object:
    if all(isinstance(key, str) and _utf8(key) for key in value) and (
        frozenset(value) not in _MARKERS
    ):
        return {key: encode(item, depth + 1) for key, item in value.items()}
    # Keys a JSON object cannot hold as they are, or a key set the decoder
    # reads as a marker: the pairs, each key encoded as a value.
    return {
        "__dict__": [
            [encode(key, depth + 1), encode(item, depth + 1)]
            for key, item in value.items()
        ]
    }


def _encode_sequence(value: list[object] | tuple[object, ...], depth: int) -> object:
    if type(value) is list:
        return [encode(item, depth + 1) for item in value]
    cls = type(value)
    try:
        return {
            "__list__": cls.__module__ + "." + cls.__qualname__,
            "items": [encode(item, depth + 1) for item in value],
        }
    except TypeError, ValueError:
        raise Unencodable from None


def _encode_structured(value: object, depth: int) -> object:
    if isinstance(value, dict) and type(value) is dict:
        return _encode_dict(value, depth)
    if isinstance(value, albedo_api.Record):
        cls = type(value)
        return {
            "__record__": cls.__module__ + "." + cls.__qualname__,
            "fields": {
                str(key): encode(item, depth + 1) for key, item in value.items()
            },
        }
    if isinstance(value, (list, tuple)):
        return _encode_sequence(value, depth)
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        cls = type(value)
        try:
            return {
                "__class__": cls.__module__ + "." + cls.__qualname__,
                "fields": {
                    field.name: encode(getattr(value, field.name), depth + 1)
                    for field in dataclasses.fields(value)
                },
            }
        except TypeError, ValueError, AttributeError:
            raise Unencodable from None
    raise Unencodable


def encode(value: object, depth: int = 0) -> object:
    """One value as connection-crossable JSON; Unencodable means a live reference.

    Dataclasses and list subclasses carry their class so the owner rebuilds the
    real object and remote results read exactly like local ones.
    """
    if depth > 32:
        raise Unencodable
    if isinstance(value, albedo_api.OutputPage):
        return {
            "__class__": "albedo_api.OutputPage",
            "fields": {"text": str(value), "next_offset": value.next_offset},
        }
    if isinstance(value, float) and not math.isfinite(value):
        # JSON has no NaN or infinity that every reader takes.
        return {"__float__": repr(value)}
    if isinstance(value, str) and not _utf8(value):
        # A lone surrogate, as a path decoded with surrogateescape holds.
        return {
            "__str__": base64.b64encode(value.encode("utf-8", "surrogatepass")).decode(
                "ascii"
            )
        }
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    if isinstance(value, (bytes, bytearray, memoryview)):
        return {"__bytes__": base64.b64encode(bytes(value)).decode("ascii")}
    return _encode_structured(value, depth)


# The key sets `decode` reads as something other than a plain dict.
_MARKERS = {
    frozenset(keys)
    for keys in (
        ["__bytes__"],
        ["__float__"],
        ["__str__"],
        ["__dict__"],
        ["__class__", "fields"],
        ["__record__", "fields"],
        ["__list__", "items"],
    )
}


def _utf8(text: str) -> bool:
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        return False
    return True


def _construct(marker: str, /, *args: object, **fields: object) -> object:
    """Construct a value with the callable named by its wire marker."""
    parts = marker.split(".")
    for end in range(len(parts) - 1, 0, -1):
        module = ".".join(parts[:end])
        try:
            obj: object = importlib.import_module(module)
        except ModuleNotFoundError as error:
            missing = error.name
            if missing is None or not (
                module == missing or module.startswith(missing + ".")
            ):
                raise
        else:
            for part in parts[end:]:
                obj = getattr(obj, part)
            break
    else:
        raise ModuleNotFoundError(marker)
    if not callable(obj):
        raise TypeError(f"{marker} is not callable")
    return obj(*args, **fields)


def _decode_dict_pairs(raw: list[object], depth: int) -> dict[object, object]:
    pairs = [
        (decode(pair[0], depth + 1), decode(pair[1], depth + 1))
        for pair in raw
        if isinstance(pair, list) and len(pair) == 2
    ]
    if len(pairs) != len(raw):
        raise InvalidValue("invalid remote dict encoding")
    try:
        return dict(pairs)
    except TypeError as error:
        raise InvalidValue("unhashable remote dict key") from error


def _decode_tagged_object(
    value: dict[str, object], keys: set[str], depth: int
) -> tuple[bool, object]:
    """A class, record or list subclass rebuilt by the name its marker holds;
    its decoded fields or items when it cannot be rebuilt."""
    for marker, part in (("__class__", "fields"), ("__record__", "fields")):
        name, raw = value.get(marker), value.get(part)
        if keys == {marker, part} and isinstance(name, str) and isinstance(raw, dict):
            fields = {str(key): decode(item, depth + 1) for key, item in raw.items()}
            with contextlib.suppress(Exception):  # noqa: AL010 -- unbuildable reads as its fields
                if marker == "__class__":
                    return True, _construct(name, **fields)
                return True, _construct(name, fields)
            return True, fields
    name, raw = value.get("__list__"), value.get("items")
    if (
        keys == {"__list__", "items"}
        and isinstance(name, str)
        and isinstance(raw, list)
    ):
        items = [decode(item, depth + 1) for item in raw]
        with contextlib.suppress(Exception):  # noqa: AL010 -- unbuildable reads as its items
            return True, _construct(name, items)
        return True, items
    return False, None


def _decode_dict(value: dict[str, object], depth: int) -> object:
    keys = set(value)
    raw_bytes = value.get("__bytes__")
    if keys == {"__bytes__"} and isinstance(raw_bytes, str):
        try:
            return base64.b64decode(raw_bytes, validate=True)
        except ValueError as error:
            raise InvalidValue("invalid remote byte encoding") from error
    raw_float = value.get("__float__")
    if keys == {"__float__"} and raw_float in ("nan", "inf", "-inf"):
        return float(str(raw_float))
    raw_str = value.get("__str__")
    if keys == {"__str__"} and isinstance(raw_str, str):
        try:
            return base64.b64decode(raw_str, validate=True).decode(
                "utf-8", "surrogatepass"
            )
        except ValueError as error:
            raise InvalidValue("invalid remote text encoding") from error
    raw_dict = value.get("__dict__")
    if keys == {"__dict__"} and isinstance(raw_dict, list):
        return _decode_dict_pairs(raw_dict, depth)
    matched, decoded = _decode_tagged_object(value, keys, depth)
    if matched:
        return decoded
    return {key: decode(item, depth + 1) for key, item in value.items()}


def decode(value: object, depth: int = 0) -> object:
    """Rebuild real objects from wire values, so remote results read like local ones.

    Nesting deeper than `encode` allows raises `InvalidValue` instead of
    exhausting the stack on what a peer sends.
    """
    if depth > 32:
        raise InvalidValue("remote value nests too deeply")
    if isinstance(value, dict):
        return _decode_dict(value, depth)
    if isinstance(value, list):
        return [decode(item, depth + 1) for item in value]
    return value

"""Cua Spaces through cua-spacesd's gRPC-Web port, without the cua CLI.

cua-spacesd serves gRPC-Web (HTTP/1.1, binary protobuf) on port 3211 and answers
gRPC reflection, so this module fetches the descriptors of each service it calls
from that server and encodes plain dicts keyed by proto field names. A computer
is a host's spacesd: its HostSpacesService lists, creates, powers and deletes
Spaces. A Space on a computer is reached through the computer's TunnelService,
which carries one TCP connection to the Space's spacesd per WebSocket.
"""

import asyncio
import base64
import contextlib
import json
import os
import re
import struct
import time
import urllib.parse
import warnings
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from dataclasses import field as dataclass_field
from pathlib import Path
from typing import Protocol, override

from albedo_api import Record, check_timeout
from albedo_api import nested_record as _record
from albedo_plugins.cua_context import STATE, CuaError, settings_section
from albedo_ws import ConnectionClosed, SimpleWebSocketClient

type RpcResult = Record | list[Record]


CALL_TIMEOUT = 60.0
DEFAULT_PACKAGE = "cua.env.v1"
# The cua.env.v1 protocol (version, revision) this binding is written and tested
# against. Revisions within a version are additive.
PROTOCOL = (1, 13)
CAPABILITIES = "cua.env.v1.SystemService/GetCapabilities"
REFLECTION = "/grpc.reflection.v1.ServerReflection/ServerReflectionInfo"
# RPCs that only read, so a request lost with its connection may be sent again.
READ_ONLY = frozenset(
    {
        REFLECTION.lstrip("/"),
        CAPABILITIES,
        "cua.env.v1.HostSpacesService/GetHostSpaces",
        "cua.env.v1.TunnelService/ListForwards",
        "cua.env.v1.ComputerService/Screenshot",
        "cua.env.v1.ComputerService/ListDisplays",
        "cua.env.v1.ComputerService/GetCursorPosition",
        "cua.env.v1.FilesystemService/Stat",
    }
)
TICKET_MARGIN = 60.0
# spacesd drops a connection idle for about 30 s (open at 25, closed at 35); reuse
# only younger ones.
IDLE_REUSE = 20.0

# FieldDescriptorProto.Type
DOUBLE, FLOAT, INT64, UINT64, INT32, FIXED64, FIXED32, BOOL, STRING = range(1, 10)
MESSAGE, BYTES, UINT32, ENUM, SFIXED32, SFIXED64, SINT32, SINT64 = range(11, 19)
_FIXED = {
    DOUBLE: "<d",
    FIXED64: "<Q",
    SFIXED64: "<q",
    FLOAT: "<f",
    FIXED32: "<I",
    SFIXED32: "<i",
}
_DELIMITED = {STRING, BYTES, MESSAGE}

GRPC_CODES = dict(
    enumerate(
        [
            "ok",
            "cancelled",
            "unknown",
            "invalid_argument",
            "deadline_exceeded",
            "not_found",
            "already_exists",
            "permission_denied",
            "resource_exhausted",
            "failed_precondition",
            "aborted",
            "out_of_range",
            "unimplemented",
            "internal",
            "unavailable",
            "data_loss",
            "unauthenticated",
        ]
    )
)


# --- protobuf wire format ---------------------------------------------------


def _varint(value: int) -> bytes:
    value &= (1 << 64) - 1
    out = bytearray()
    while value > 0x7F:
        out.append(value & 0x7F | 0x80)
        value >>= 7
    out.append(value)
    return out.take_bytes()


def _read_varint(data: bytes, pos: int) -> tuple[int, int]:
    result = shift = 0
    while True:
        if pos >= len(data) or shift > 63:
            raise ValueError("truncated or overlong varint")
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return result, pos


def _wire_fields(data: bytes) -> list[tuple[int, int, int | bytes]]:
    """Each (number, wire type, value) in order: varints as ints, the rest as bytes."""
    fields: list[tuple[int, int, int | bytes]] = []
    pos = 0
    while pos < len(data):
        key, pos = _read_varint(data, pos)
        number, wire = key >> 3, key & 7
        value: int | bytes
        if wire == 0:
            value, pos = _read_varint(data, pos)
        elif wire in (1, 5):
            size = 8 if wire == 1 else 4
            value, pos = data[pos : pos + size], pos + size
        elif wire == 2:
            size, pos = _read_varint(data, pos)
            value, pos = data[pos : pos + size], pos + size
        else:
            raise ValueError(f"unsupported wire type {wire} for field {number}")
        if pos > len(data) or number == 0:
            raise ValueError("truncated protobuf message")
        fields.append((number, wire, value))
    return fields


def _signed(value: int, bits: int = 64) -> int:
    return value - (1 << bits) if value >= 1 << (bits - 1) else value


@dataclass(frozen=True)
class _Field:
    name: str
    number: int
    type: int
    repeated: bool = False
    type_name: str = ""
    json_name: str = ""


@dataclass
class _Message:
    name: str
    fields: dict[int, _Field]
    map_entry: bool = False
    by_name: dict[str, _Field] = dataclass_field(default_factory=dict)

    def __post_init__(self) -> None:
        for spec in self.fields.values():
            self.by_name[spec.name] = spec
            if spec.json_name:
                self.by_name.setdefault(spec.json_name, spec)


@dataclass(frozen=True)
class _Method:
    path: str
    input: str
    output: str


def _expect[T](value: object, expected: type[T]) -> T:
    if isinstance(value, expected):
        return value
    raise ValueError(f"expected {expected.__name__}, got {type(value).__name__}")


class _Decoded(dict[str, object]):
    """Fields present on the wire. Readers check the fields their RPC uses."""

    __slots__ = ()

    def required[T](self, name: str, expected: type[T]) -> T:
        return _expect(self[name], expected)

    def field[T](self, name: str, expected: type[T], default: T) -> T:
        return _expect(self.get(name, default), expected)

    def message(self, name: str) -> _Decoded:
        if name not in self:
            return _Decoded()
        return _expect(self[name], _Decoded)

    def repeated[T](self, name: str, expected: type[T]) -> Iterable[T]:
        if name in self:
            for value in _expect(self[name], list):
                yield _expect(value, expected)


class _Schema:
    """Messages, enums and methods by fully qualified name ('.pkg.Name',
    'pkg.Service/Method')."""

    def __init__(self, base: _Schema | None = None) -> None:
        self.messages: dict[str, _Message] = dict(base.messages) if base else {}
        self.enums: dict[str, dict[str, int]] = dict(base.enums) if base else {}
        self.methods: dict[str, _Method] = {}
        self.files: set[str] = set()

    def define(self, name: str, *fields: _Field, map_entry: bool = False) -> None:
        self.messages[name] = _Message(name, {f.number: f for f in fields}, map_entry)

    def message(self, name: str) -> _Message:
        found = self.messages.get(name)
        if found is None:
            raise CuaError(f"no descriptor for {name.lstrip('.')}", code="unknown_type")
        return found

    def add_file(self, raw: bytes) -> list[str]:
        """Register one serialized FileDescriptorProto; returns the files it imports."""
        file = BOOTSTRAP.decode(".google.protobuf.FileDescriptorProto", raw)
        name = file.field("name", str, "")
        if name in self.files:
            return []
        self.files.add(name)
        package = file.field("package", str, "")
        scope = f".{package}" if package else ""
        for message in file.repeated("message_type", _Decoded):
            self._add_message(scope, message)
        for enum in file.repeated("enum_type", _Decoded):
            self._add_enum(scope, enum)
        for service in file.repeated("service", _Decoded):
            qualified = f"{package}.{service['name']}" if package else service["name"]
            for method in service.repeated("method", _Decoded):
                path = f"{qualified}/{method['name']}"
                self.methods[path] = _Method(
                    path,
                    method.field("input_type", str, ""),
                    method.field("output_type", str, ""),
                )
        return list(file.repeated("dependency", str))

    def _add_message(
        self,
        scope: str,
        message: _Decoded,
    ) -> None:
        name = f"{scope}.{message['name']}"
        self.define(
            name,
            *(
                _Field(
                    f.required("name", str),
                    f.field("number", int, 0),
                    f.field("type", int, 0),
                    f.get("label") == 3,
                    f.field("type_name", str, ""),
                    f.field("json_name", str, ""),
                )
                for f in message.repeated("field", _Decoded)
            ),
            map_entry=bool(message.message("options").get("map_entry")),
        )
        for nested in message.repeated("nested_type", _Decoded):
            self._add_message(name, nested)
        for enum in message.repeated("enum_type", _Decoded):
            self._add_enum(name, enum)

    def _add_enum(self, scope: str, enum: _Decoded) -> None:
        self.enums[f"{scope}.{enum['name']}"] = {
            v.required("name", str): v.field("number", int, 0)
            for v in enum.repeated("value", _Decoded)
        }

    # decoding

    def _decode_wire_items(
        self, spec: _Field, wire: int, value: int | bytes
    ) -> list[object]:
        if spec.repeated and wire == 2 and spec.type not in _DELIMITED:
            return self._unpack(spec, value if isinstance(value, bytes) else b"")
        return [self._value(spec, wire, value)]

    def _materialize_maps(self, message: _Message, out: _Decoded) -> None:
        for spec in message.fields.values():
            if spec.name in out and self._is_map(spec):
                entry = self.message(spec.type_name).fields
                out[spec.name] = {
                    item.get("key", _default(entry[1])): item.get(
                        "value", _default(entry[2])
                    )
                    for item in out.repeated(spec.name, _Decoded)
                }

    def decode(self, type_name: str, data: bytes) -> _Decoded:
        """The message as a dict of the fields present on the wire, maps as dicts."""
        message = self.message(type_name)
        out = _Decoded()
        for number, wire, value in _wire_fields(data):
            spec = message.fields.get(number)
            if spec is None:
                continue
            items = self._decode_wire_items(spec, wire, value)
            if spec.repeated:
                _expect(out.setdefault(spec.name, []), list).extend(items)
            else:
                out[spec.name] = items[-1]
        self._materialize_maps(message, out)
        return out

    def _is_map(self, spec: _Field) -> bool:
        target = self.messages.get(spec.type_name)
        return spec.type == MESSAGE and target is not None and target.map_entry

    def _unpack(self, spec: _Field, data: bytes) -> list[object]:
        if spec.type in _FIXED:
            size = struct.calcsize(_FIXED[spec.type])
            return [
                self._value(spec, 1 if size == 8 else 5, data[i : i + size])
                for i in range(0, len(data), size)
            ]
        items, pos = [], 0
        while pos < len(data):
            raw, pos = _read_varint(data, pos)
            items.append(self._value(spec, 0, raw))
        return items

    def _decode_varint(self, spec: _Field, value: int) -> object:
        kind = spec.type
        if kind == BOOL:
            return bool(value)
        if kind in (INT32, INT64):
            return _signed(value)
        if kind in (SINT32, SINT64):
            return (value >> 1) ^ -(value & 1)
        if kind == ENUM:
            names = self.enums.get(spec.type_name, {})
            return next(
                (n for n, v in names.items() if v == _signed(value)), _signed(value)
            )
        return value

    def _value(self, spec: _Field, wire: int, value: int | bytes) -> object:
        if isinstance(value, int):
            return self._decode_varint(spec, value)
        kind = spec.type
        if kind in _FIXED:
            return struct.unpack(_FIXED[kind], value)[0]
        if kind == STRING:
            return value.decode("utf-8", "replace")
        if kind == MESSAGE:
            return self.decode(spec.type_name, value)
        if kind == BYTES:
            return bytes(value)
        raise ValueError(
            f"field {spec.name} has wire type {wire} for proto type {kind}"
        )

    # encoding

    def _prepare_field_items(
        self, key: str, spec: _Field, item: object
    ) -> list[object]:
        if self._is_map(spec):
            if not isinstance(item, Mapping):
                raise CuaError(f"{key} takes a mapping", code="invalid_request")
            return [{"key": k, "value": v} for k, v in item.items()]
        if spec.repeated:
            if isinstance(item, (str, bytes, Mapping)) or not isinstance(
                item, Iterable
            ):
                raise CuaError(f"{key} takes a list", code="invalid_request")
            return list(item)
        return [item]

    def _encode_field_items(
        self, type_name: str, spec: _Field, items: list[object]
    ) -> bytearray:
        encoded = bytearray()
        for one in items:
            try:
                encoded += self._encode_field(spec, one)
            except (TypeError, ValueError, OverflowError, struct.error) as error:
                raise CuaError(
                    f"{type_name.lstrip('.')}.{spec.name}: {error}",
                    code="invalid_request",
                ) from error
        return encoded

    def encode(self, type_name: str, value: Mapping[str, object]) -> bytes:
        """Serialize a dict keyed by proto (or JSON) field names; None values
        are skipped."""
        message = self.message(type_name)
        out = bytearray()
        for key, item in value.items():
            if item is None:
                continue
            spec = message.by_name.get(key)
            if spec is None:
                raise CuaError(
                    f"{type_name.lstrip('.')} has no field {key!r}; its fields are "
                    + ", ".join(f.name for f in message.fields.values()),
                    code="invalid_request",
                )
            items = self._prepare_field_items(key, spec, item)
            out += self._encode_field_items(type_name, spec, items)
        return out.take_bytes()

    def _encode_delimited(self, spec: _Field, value: object) -> bytes:
        kind = spec.type
        if kind == MESSAGE:
            if spec.type_name == ".google.protobuf.Duration" and isinstance(
                value, (int, float)
            ):
                value = {"seconds": int(value), "nanos": round((value % 1) * 1e9)}
            if not isinstance(value, Mapping):
                raise TypeError(f"expected a dict, got {type(value).__name__}")
            payload = self.encode(spec.type_name, value)
        elif isinstance(value, str):
            payload = value.encode("utf-8")
        elif isinstance(value, (bytes, bytearray, memoryview)) and kind == BYTES:
            payload = bytes(value)
        else:
            expected = "bytes" if kind == BYTES else "str"
            raise TypeError(f"expected {expected}, got {type(value).__name__}")
        return _varint(spec.number << 3 | 2) + _varint(len(payload)) + payload

    def _encode_field(self, spec: _Field, value: object) -> bytes:
        kind = spec.type
        if kind in _DELIMITED:
            return self._encode_delimited(spec, value)
        if kind in _FIXED:
            fmt = _FIXED[kind]
            return _varint(
                spec.number << 3 | (1 if struct.calcsize(fmt) == 8 else 5)
            ) + struct.pack(fmt, value)
        if kind == ENUM:
            encoded = self._enum_number(spec.type_name, value)
        elif kind == BOOL:
            encoded = int(bool(value))
        elif not isinstance(value, int):
            raise TypeError(f"expected an int, got {type(value).__name__}")
        elif kind in (SINT32, SINT64):
            encoded = (value << 1) ^ (value >> 63)
        else:
            encoded = value
        return _varint(spec.number << 3) + _varint(encoded)

    def _enum_number(self, type_name: str, value: object) -> int:
        if isinstance(value, int):
            return value
        names = self.enums.get(type_name, {})
        prefix = (
            re.sub(r"(?<!^)(?=[A-Z])", "_", type_name.rsplit(".", 1)[-1]).upper() + "_"
        )
        for candidate in (str(value), prefix + str(value).upper()):
            if candidate in names:
                return names[candidate]
        raise ValueError(f"{value!r} is not one of {', '.join(names)}")


def _default(spec: _Field) -> object:
    if spec.type == STRING:
        return ""
    if spec.type == BYTES:
        return b""
    if spec.type == BOOL:
        return False
    if spec.type == MESSAGE:
        return {}
    return 0.0 if spec.type in (DOUBLE, FLOAT) else 0


# descriptor.proto, reflection and google.rpc.Status: enough to read the rest.
# A line at the margin names a message, then lists its fields, continued on
# indented lines, as `number name type` separated by commas. `type*` is
# repeated; `.Name` is a message in the same package, `.pkg.Name` a full name.
_BOOTSTRAP = """
google.protobuf.FileDescriptorProto 1 name string, 2 package string,
  3 dependency string*, 4 message_type .DescriptorProto*,
  5 enum_type .EnumDescriptorProto*, 6 service .ServiceDescriptorProto*
google.protobuf.DescriptorProto 1 name string, 2 field .FieldDescriptorProto*,
  3 nested_type .DescriptorProto*, 4 enum_type .EnumDescriptorProto*,
  7 options .MessageOptions
google.protobuf.MessageOptions 7 map_entry bool
google.protobuf.FieldDescriptorProto 1 name string, 3 number int32, 4 label int32,
  5 type int32, 6 type_name string, 10 json_name string
google.protobuf.EnumDescriptorProto 1 name string, 2 value .EnumValueDescriptorProto*
google.protobuf.EnumValueDescriptorProto 1 name string, 2 number int32
google.protobuf.ServiceDescriptorProto 1 name string, 2 method .MethodDescriptorProto*
google.protobuf.MethodDescriptorProto 1 name string, 2 input_type string,
  3 output_type string
grpc.reflection.v1.ServerReflectionRequest 3 file_by_filename string,
  4 file_containing_symbol string, 7 list_services string
grpc.reflection.v1.ServerReflectionResponse
  4 file_descriptor_response .FileDescriptorResponse,
  6 list_services_response .ListServiceResponse, 7 error_response .ErrorResponse
grpc.reflection.v1.FileDescriptorResponse 1 file_descriptor_proto bytes*
grpc.reflection.v1.ListServiceResponse 1 service .ServiceResponse*
grpc.reflection.v1.ServiceResponse 1 name string
grpc.reflection.v1.ErrorResponse 1 error_code int32, 2 error_message string
google.rpc.Status 1 code int32, 2 message string, 3 details .google.protobuf.Any*
google.protobuf.Any 1 type_url string, 2 value bytes
"""
_SCALARS = {"string": STRING, "bytes": BYTES, "bool": BOOL, "int32": INT32}


def _bootstrap_field(package: str, spec: str) -> _Field:
    number, name, kind = spec.split()
    repeated, kind = kind.endswith("*"), kind.removesuffix("*")
    if not kind.startswith("."):
        return _Field(name, int(number), _SCALARS[kind], repeated)
    type_name = kind if kind.count(".") > 1 else f".{package}{kind}"
    return _Field(name, int(number), MESSAGE, repeated, type_name)


def _bootstrap() -> _Schema:
    schema = _Schema()
    for entry in re.split(r"\n(?=\S)", _BOOTSTRAP.strip()):
        name, fields = entry.split(None, 1)
        package = name.rpartition(".")[0]
        specs = fields.split(",")
        schema.define("." + name, *(_bootstrap_field(package, s) for s in specs))
    return schema


BOOTSTRAP = _bootstrap()


# --- gRPC-Web over HTTP/1.1 --------------------------------------------------


def grpc_frame(payload: bytes, *, trailer: bool = False) -> bytes:
    return bytes((0x80 if trailer else 0,)) + struct.pack(">I", len(payload)) + payload


def grpc_frames(body: bytes) -> tuple[list[bytes], dict[str, str]]:
    """The data messages and trailer metadata of a gRPC-Web response body."""
    messages: list[bytes] = []
    trailers: dict[str, str] = {}
    pos = 0
    while pos < len(body):
        if pos + 5 > len(body):
            raise ValueError("truncated gRPC-Web frame header")
        flags, size = body[pos], struct.unpack(">I", body[pos + 1 : pos + 5])[0]
        payload = body[pos + 5 : pos + 5 + size]
        if len(payload) != size:
            raise ValueError("truncated gRPC-Web frame")
        pos += 5 + size
        if flags & 0x80:
            for line in payload.decode("latin-1").split("\r\n"):
                key, sep, value = line.partition(":")
                if sep:
                    trailers[key.strip().lower()] = value.strip()
        else:
            messages.append(payload)
    return messages, trailers


def _head(raw: bytes) -> tuple[int, dict[str, str]]:
    """Status and lowercased headers of an HTTP/1.1 response head."""
    lines = raw.decode("latin-1").rstrip("\r\n").split("\r\n")
    parts = lines[0].split(" ", 2)
    if len(parts) < 2 or not parts[0].startswith("HTTP/") or not parts[1].isdigit():
        raise ValueError(f"not an HTTP response: {lines[0][:80]!r}")
    headers: dict[str, str] = {}
    for line in lines[1:]:
        key, _, value = line.partition(":")
        name = key.strip().lower()
        headers[name] = (
            f"{headers[name]}, {value.strip()}" if name in headers else value.strip()
        )
    return int(parts[1]), headers


class _NotSent(ConnectionError):
    """The connection was gone before any byte of the request was written."""


class _Channel(Protocol):
    async def send(self, data: bytes) -> None: ...
    async def receive(self) -> bytes: ...
    async def close(self) -> None: ...


class _Connection:
    """A channel with the bytes received past the last response, kept between
    requests."""

    def __init__(self, channel: _Channel) -> None:
        self.channel = channel
        self.buffer = bytearray()

    async def _fill(self) -> bool:
        chunk = await self.channel.receive()
        self.buffer += chunk
        return bool(chunk)

    async def until(self, marker: bytes) -> bytes:
        while (end := self.buffer.find(marker)) < 0:
            if not await self._fill():
                raise ConnectionError("connection closed mid-response")
        return self.buffer.take_bytes(end + len(marker))

    async def exactly(self, size: int) -> bytes:
        while len(self.buffer) < size:
            if not await self._fill():
                raise ConnectionError("connection closed mid-response")
        return self.buffer.take_bytes(size)

    async def closed_while_idle(self) -> bool:
        """Whether the peer closed the connection, or wrote to it, since the
        last response."""
        try:
            async with asyncio.timeout(0):
                await self._fill()
        except TimeoutError:
            return bool(self.buffer)
        return True

    async def response(self) -> tuple[int, dict[str, str], bytes, bool]:
        """The next response: status, headers, body, and whether the connection
        stays usable."""
        status, headers = _head(await self.until(b"\r\n\r\n"))
        reusable = "close" not in headers.get("connection", "").lower()
        if "chunked" in headers.get("transfer-encoding", "").lower():
            body = bytearray()
            while size := int((await self.until(b"\r\n")).split(b";", 1)[0], 16):
                body += await self.exactly(size)
                await self.exactly(2)
            while await self.until(b"\r\n") != b"\r\n":
                pass  # trailer fields
            return status, headers, body.take_bytes(), reusable
        if "content-length" in headers:
            body = await self.exactly(int(headers["content-length"]))
            return status, headers, body, reusable
        while await self._fill():
            pass
        return status, headers, self.buffer.take_bytes(), False

    async def close(self) -> None:
        await self.channel.close()


class _TcpChannel:
    def __init__(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        self.reader, self.writer = reader, writer

    async def send(self, data: bytes) -> None:
        if self.writer.is_closing():
            raise _NotSent("connection closed before sending")
        self.writer.write(data)
        await self.writer.drain()

    async def receive(self) -> bytes:
        return await self.reader.read(1 << 16)

    async def close(self) -> None:
        self.writer.close()
        with contextlib.suppress(OSError):
            await self.writer.wait_closed()


class _TunnelChannel:
    def __init__(self, ws: SimpleWebSocketClient) -> None:
        self.ws = ws

    async def send(self, data: bytes) -> None:
        try:
            await self.ws.send(data)
        except ConnectionClosed as error:
            raise _NotSent(str(error)) from error  # raised before writing anything

    async def receive(self) -> bytes:
        try:
            return await self.ws.recv_bytes()
        except ConnectionClosed:
            return b""

    async def close(self) -> None:
        with contextlib.suppress(OSError, ConnectionClosed):
            await self.ws.close()


def _status_error(
    trailers: Mapping[str, str], rpc: str, schema: _Schema
) -> Exception | None:
    status = int(trailers.get("grpc-status", "0") or 0)
    if status == 0:
        return None
    message = urllib.parse.unquote(trailers.get("grpc-message", "")) or f"{rpc} failed"
    details: dict[str, object] = {}
    packed = trailers.get("grpc-status-details-bin", "")
    if packed:
        with contextlib.suppress(ValueError, KeyError, IndexError):
            rich = BOOTSTRAP.decode(
                ".google.rpc.Status",
                base64.b64decode(packed + "=" * (-len(packed) % 4)),
            )
            for item in rich.repeated("details", _Decoded):
                type_name = "." + item.field("type_url", str, "").rsplit("/", 1)[-1]
                if type_name in schema.messages:
                    details.update(
                        schema.decode(type_name, item.field("value", bytes, b""))
                    )
    details.pop("message", None)
    return CuaError(
        message,
        code=GRPC_CODES.get(status, "grpc_error"),
        grpc_status=status,
        rpc=rpc,
        **details,
    )


def protocol_verdict(server: tuple[int, int]) -> str:
    """Return "ok" for PROTOCOL, "newer" for a later revision of its version,
    else "incompatible"."""
    if server[0] != PROTOCOL[0] or server[1] < PROTOCOL[1]:
        return "incompatible"
    return "newer" if server[1] > PROTOCOL[1] else "ok"


class Endpoint:
    """One cua-spacesd: a base URL, or a port on a computer's loopback
    reached through its tunnel."""

    def __init__(
        self,
        url: str,
        token: str | None,
        *,
        via: Endpoint | None = None,
        port: int | None = None,
    ) -> None:
        self.url, self.token, self.via, self.port = url.rstrip("/"), token, via, port
        self.schema = _Schema(BOOTSTRAP)
        self._ticket: tuple[str, float] | None = None
        self._idle: list[tuple[_Connection, float]] = []
        self.protocol: tuple[int, int] | None = None

    @override
    def __getstate__(self) -> dict[str, object]:
        # Connections do not survive a namespace save; the next request opens one.
        return {**self.__dict__, "_idle": []}

    async def close(self) -> None:
        """Close the idle kept-alive connections."""
        while self._idle:
            await self._idle.pop()[0].close()

    async def _open(self, timeout: float) -> _Channel:
        if self.via is None:
            parts = urllib.parse.urlsplit(self.url)
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(
                    parts.hostname,
                    parts.port or (443 if parts.scheme == "https" else 80),
                    ssl=parts.scheme == "https" or None,
                    limit=1 << 20,
                ),
                timeout,
            )
            return _TcpChannel(reader, writer)
        if self._ticket is None or self._ticket[1] - time.time() < TICKET_MARGIN:
            forward = (
                await self.via.call(
                    "TunnelService/Forward", {"port": self.port}, timeout=timeout
                )
            )[0]
            timestamp = forward.message("expires_at")
            expires = (
                float(timestamp.required("seconds", int))
                if "seconds" in timestamp
                else time.time() + 600
            )
            self._ticket = (forward.required("ws_path", str), expires)
        base = self.via.url.replace("http://", "ws://", 1).replace(
            "https://", "wss://", 1
        )
        try:
            ws = await SimpleWebSocketClient.connect(
                base + self._ticket[0], timeout=timeout
            )
        except ConnectionClosed:
            # An expired or revoked ticket: ask for a new one next time.
            self._ticket = None
            raise
        return _TunnelChannel(ws)

    async def _checkout(self, timeout: float) -> _Connection:
        """An idle connection the peer has not closed, or a new one."""
        while self._idle:
            connection, since = self._idle.pop()
            fresh = time.monotonic() - since < IDLE_REUSE
            if fresh and not await connection.closed_while_idle():
                return connection
            await connection.close()
        return _Connection(await self._open(timeout))

    async def _send_with_retry(
        self, message: bytes, *, read_only: bool, limit: float
    ) -> tuple[int, dict[str, str], bytes]:
        retried = False
        while True:
            connection = await self._checkout(limit)
            try:
                await connection.channel.send(message)
                status, answer, data, reusable = await connection.response()
            except BaseException as error:
                # A cancelled request leaves its connection mid-response, and
                # closing it is what makes spacesd stop the work.
                await connection.close()
                unsent = isinstance(error, _NotSent)
                lost = isinstance(error, (OSError, ConnectionClosed))
                if lost and not retried and (read_only or unsent):
                    retried = True
                    continue
                raise
            if reusable:
                self._idle.append((connection, time.monotonic()))
            else:
                await connection.close()
            return status, answer, data

    async def request(
        self,
        method: str,
        path: str,
        body: bytes = b"",
        headers: Mapping[str, str] | None = None,
        *,
        read_only: bool = False,
        timeout: float = CALL_TIMEOUT,
    ) -> tuple[int, dict[str, str], bytes]:
        """One HTTP/1.1 exchange with this spacesd, on a kept-alive connection
        when one is idle.

        A connection the peer closed while idle is never used. After a lost
        connection the request is sent once more, at most, and only if no byte of
        it was written or it is read_only: once spacesd may have received it, it
        may have run, and a second send could run it twice.
        """
        check_timeout(timeout)
        host = (
            urllib.parse.urlsplit(self.url).netloc
            if self.via is None
            else f"127.0.0.1:{self.port}"
        )
        lines = [
            f"{method} {path} HTTP/1.1",
            f"Host: {host}",
            f"Content-Length: {len(body)}",
        ]
        lines += [f"{k}: {v}" for k, v in (headers or {}).items()]
        message = "\r\n".join(lines).encode("latin-1") + b"\r\n\r\n" + body
        try:
            async with asyncio.timeout(timeout):
                return await self._send_with_retry(
                    message, read_only=read_only, limit=timeout
                )
        except TimeoutError:
            raise CuaError(
                f"{path} timed out after {timeout:g}s", code="timeout", url=self.url
            ) from None
        except (OSError, ValueError, ConnectionClosed) as error:
            raise CuaError(
                f"could not reach spacesd at {self.describe()}: {error}",
                code="unreachable",
            ) from error

    def describe(self) -> str:
        return (
            self.url if self.via is None else f"{self.via.url} → 127.0.0.1:{self.port}"
        )

    def _auth(self) -> dict[str, str]:
        return {"authorization": f"Bearer {self.token}"} if self.token else {}

    async def _grpc(
        self,
        path: str,
        payload: bytes,
        timeout: float,
    ) -> list[bytes]:
        status, headers, body = await self.request(
            "POST",
            "/" + path,
            grpc_frame(payload),
            {
                "content-type": "application/grpc-web+proto",
                "x-grpc-web": "1",
                **self._auth(),
            },
            read_only=path in READ_ONLY,
            timeout=timeout,
        )
        if status != 200:
            raise CuaError(
                f"{path}: spacesd answered HTTP {status}",
                code="http_error",
                status=status,
                body=body[:300].decode("utf-8", "replace"),
            )
        messages, trailers = grpc_frames(body)
        failure = _status_error(
            {**headers, **trailers}, path.rsplit(".", 1)[-1], self.schema
        )
        if failure is not None:
            raise failure
        return messages

    async def _reflect(
        self,
        request: dict[str, str],
        timeout: float,
    ) -> None:
        pending: list[dict[str, str]] = [request]
        while pending:
            payload = BOOTSTRAP.encode(
                ".grpc.reflection.v1.ServerReflectionRequest", pending.pop()
            )
            for raw in await self._grpc(REFLECTION.lstrip("/"), payload, timeout):
                answer = BOOTSTRAP.decode(
                    ".grpc.reflection.v1.ServerReflectionResponse", raw
                )
                if "error_response" in answer:
                    error = answer.message("error_response")
                    raise CuaError(
                        f"reflection: {error.get('error_message', 'failed')}",
                        code="reflection_failed",
                        grpc_status=error.get("error_code", 0),
                    )
                files = answer.message("file_descriptor_response").repeated(
                    "file_descriptor_proto", bytes
                )
                for imported in [
                    dep for blob in files for dep in self.schema.add_file(blob)
                ]:
                    if imported not in self.schema.files:
                        pending.append({"file_by_filename": imported})

    async def method(
        self,
        name: str,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> _Method:
        """The method `Service/Method` (package cua.env.v1 unless given),
        described by reflection."""
        path = name.lstrip("/")
        if "." not in path.split("/", 1)[0]:
            path = f"{DEFAULT_PACKAGE}.{path}"
        if "/" not in path:
            raise CuaError(
                f"method names look like 'ComputerService/Screenshot', got {name!r}",
                code="invalid_request",
            )
        if path not in self.schema.methods:
            await self._reflect(
                {"file_containing_symbol": path.split("/", 1)[0]}, timeout
            )
        found = self.schema.methods.get(path)
        if found is None:
            raise CuaError(
                f"{path} is not served by {self.describe()}", code="unknown_method"
            )
        return found

    async def call(
        self,
        name: str,
        request: Mapping[str, object] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> list[_Decoded]:
        """Every response message of one call; a unary call answers with one."""
        method = await self.method(name, timeout=timeout)
        if method.path != CAPABILITIES:
            await self._check_protocol(timeout)
        payload = self.schema.encode(method.input, request or {})
        return [
            self.schema.decode(method.output, raw)
            for raw in await self._grpc(method.path, payload, timeout)
        ]

    async def _check_protocol(self, timeout: float) -> None:
        """Read the server's protocol once; raise on every call while it is
        incompatible."""
        if self.protocol is None:
            caps = (await self.call(CAPABILITIES, timeout=timeout))[0]
            self.protocol = (
                caps.field("protocol_version", int, 0),
                caps.field("protocol_revision", int, 0),
            )
            if protocol_verdict(self.protocol) == "newer":
                warnings.warn(
                    f"spacesd at {self.describe()} speaks cua.env.v1 "
                    f"{_dotted(self.protocol)}, newer than the {_dotted(PROTOCOL)} "
                    "this binding is built against; revisions are additive, so "
                    "the calls it makes still decode.",
                    RuntimeWarning,
                    stacklevel=2,
                )
        if protocol_verdict(self.protocol) == "incompatible":
            raise CuaError(
                (
                    f"spacesd at {self.describe()} speaks cua.env.v1 "
                    f"{_dotted(self.protocol)}; this binding is built against "
                    f"{_dotted(PROTOCOL)} and needs that version at that "
                    "revision or later."
                ),
                code="protocol_mismatch",
                built_against=_dotted(PROTOCOL),
                server=_dotted(self.protocol),
            )


def _dotted(protocol: tuple[int, int]) -> str:
    return f"{protocol[0]}.{protocol[1]}"


# --- the API ------------------------------------------------------------------

DEFAULT_PORT = 3211
CREATE_TIMEOUT = 600.0
SIGNED_URL_TTL = 300
KEY_ALIASES = frozendict(
    {
        "ctrl": "control",
        "cmd": "meta",
        "command": "meta",
        "super": "meta",
        "win": "meta",
        "option": "alt",
        "opt": "alt",
        "return": "enter",
        "esc": "escape",
        "up": "arrow_up",
        "down": "arrow_down",
        "left": "arrow_left",
        "right": "arrow_right",
    }
)
SCROLL = frozendict({"down": (0, 1), "up": (0, -1), "right": (1, 0), "left": (-1, 0)})
# Endpoints this kernel opened, so reflection and tunnel tickets are reused:
# computers by (url, token), and Spaces by (computer url, Space name). A Space
# is in _routes once create() made it or space() was given its port and token.
_hosts: dict[tuple[str, str | None], Endpoint] = {}
_routes: dict[tuple[str, str], Endpoint] = {}


def _host(url: str, token: str | None) -> Endpoint:
    if (url, token) not in _hosts:
        _hosts[url, token] = Endpoint(url, token)
    return _hosts[url, token]


async def close_all() -> None:
    """Close the idle connections of every endpoint this kernel opened."""
    for endpoint in [*_hosts.values(), *_routes.values()]:
        await endpoint.close()


def normalize_url(target: str) -> str:
    """`http://host:port` for a host, `host:port` or URL; spacesd's port 3211
    by default."""
    text = target.strip()
    parts = urllib.parse.urlsplit(text if "://" in text else "http://" + text)
    if (
        parts.scheme not in ("http", "https")
        or not parts.hostname
        or parts.path.strip("/")
    ):
        raise CuaError(f"not a spacesd address: {target!r}", code="invalid_target")
    host = f"[{parts.hostname}]" if ":" in parts.hostname else parts.hostname
    return f"{parts.scheme}://{host}:{parts.port or DEFAULT_PORT}"


def parse_computers(table: object) -> dict[str, str]:
    """The `cua.computers` table of extensions.json as normalized URLs by name."""
    if not isinstance(table, dict) or not all(
        isinstance(k, str) and isinstance(v, str) for k, v in table.items()
    ):
        raise CuaError(
            "extensions.json cua.computers maps names to host:port addresses",
            code="invalid_settings",
        )
    return {name: normalize_url(address) for name, address in table.items()}


def token_variable(name: str) -> str:
    """The environment variable holding a computer's spacesd token."""
    return "CUA_ENV_TOKEN_" + re.sub(r"[^A-Z0-9]", "_", name.upper())


def _configured() -> dict[str, str]:
    return parse_computers(settings_section().get("computers") or {})


def _space_ref(space: Space | str) -> str:
    if isinstance(space, Space):
        return space.id
    text = str(space)
    return text if ":" in text else f"local:{text}"


def _point(x: float, y: float) -> dict[str, float]:
    return {"x": float(x), "y": float(y)}


def _key(name: str) -> dict[str, str]:
    if len(name) == 1:
        return {"character": name}
    return {"named": KEY_ALIASES.get(name.lower(), name)}


class Screenshot(bytes):
    """PNG bytes of a Space's screen, with `width`, `height`, `scale` and `id`."""

    width: int
    height: int
    scale: float
    id: str

    @override
    def __repr__(self) -> str:
        return f"<Screenshot {self.width}x{self.height} png, {len(self)} bytes>"


class Space(Record):
    """One Space: run commands, read the screen, send input and copy files
    over its cua-spacesd."""

    def __init__(
        self,
        info: Mapping[str, object],
        *,
        endpoint: Endpoint | None = None,
        computer: Computer | None = None,
    ) -> None:
        super().__init__(info)
        self._endpoint = endpoint
        self._computer = computer
        self._shot: str | None = None

    @property
    def id(self) -> str:
        return self.get("local_space") or self["id"]

    def _reach(self) -> Endpoint:
        if self._endpoint is None:
            raise CuaError(
                (
                    f"no route to Space {self.get('name')}: "
                    "its spacesd port and token are unknown"
                ),
                code="endpoint_unknown",
                recovery=(
                    "Spaces created with computer.create() in this kernel are "
                    "reachable; for another, pass "
                    "computer.space(name, port=..., token=...) with its "
                    "spacesd port on the host."
                ),
            )
        return self._endpoint

    async def call(
        self,
        method: str,
        request: Mapping[str, object] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
        **fields: object,
    ) -> RpcResult:
        """Call any cua.env.v1 RPC (`'ComputerService/Screenshot'`) with proto
        field names."""
        answers = await self._reach().call(
            method, {**(request or {}), **fields}, timeout=timeout
        )
        return (
            _record(answers[0]) if len(answers) == 1 else [_record(a) for a in answers]
        )

    async def caps(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """SystemService.GetCapabilities: version, OS, displays and features."""
        return await self.call("SystemService/GetCapabilities", timeout=timeout)

    async def exec(
        self,
        program: str,
        *args: str,
        cwd: str | None = None,
        env: Mapping[str, str] | None = None,
        user: str | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Run program with args (no shell) and wait; returns exit_code,
        stdout, stderr, timed_out, signal."""
        check_timeout(timeout)
        config = {
            "command": program,
            "args": list(args),
            "cwd": cwd,
            "env": env,
            "user": user,
            "timeout": timeout,
        }
        events = await self._reach().call(
            "ProcessService/StartProcess",
            {"config": config, "kill_on_disconnect": True},
            timeout=timeout + 15,
        )
        stdout, stderr, end = bytearray(), bytearray(), _Decoded()
        for item in events:
            event = item.message("event")
            data = event.message("data")
            stdout += data.field("stdout", bytes, b"") + data.field("pty", bytes, b"")
            stderr += data.field("stderr", bytes, b"")
            end = event.field("end", _Decoded, end)
        if "exit_code" not in end and end.get("error"):
            raise CuaError(
                f"{program}: {end['error']}", code="exec_failed", program=program
            )
        return Record(
            {
                "exit_code": end.get("exit_code"),
                "stdout": stdout.decode("utf-8", "replace"),
                "stderr": stderr.decode("utf-8", "replace"),
                "timed_out": bool(end.get("timed_out")),
                "signal": end.get("signal_name") or None,
            }
        )

    async def screenshot(
        self,
        *,
        max_dimension: int | None = None,
        attach: bool = True,
        timeout: float = CALL_TIMEOUT,
    ) -> Screenshot:
        """Capture the primary display as PNG and attach it; later input uses
        its pixel coordinates."""
        answer = (
            await self._reach().call(
                "ComputerService/Screenshot",
                {"format": "png", "max_dimension": max_dimension},
                timeout=timeout,
            )
        )[0]
        shot = Screenshot(answer.field("image", bytes, b""))
        size = answer.message("image_size")
        shot.width, shot.height = (
            size.field("width", int, 0),
            size.field("height", int, 0),
        )
        shot.scale, shot.id = (
            answer.field("scale", float, 1.0),
            answer.field("screenshot_id", str, ""),
        )
        self._shot = shot.id or None
        attach_media = STATE.attach_media
        if attach and shot and attach_media is not None:
            try:
                attach_media(bytes(shot))
            except Exception as error:  # noqa: BLE001 -- media attachment failure warns without losing screenshot
                warnings.warn(f"screenshot not attached: {error}", stacklevel=2)
        return shot

    def _target(self) -> dict[str, str]:
        if self._shot:
            return {"space": "screenshot", "screenshot_id": self._shot}
        return {"space": "screen"}

    async def _pointer(
        self,
        action: str,
        body: Mapping[str, object],
        timeout: float,
    ) -> RpcResult:
        return await self.call(
            "ComputerService/Pointer",
            {"target": self._target(), action: body},
            timeout=timeout,
        )

    async def _keyboard(
        self,
        action: str,
        body: Mapping[str, object],
        timeout: float,
    ) -> RpcResult:
        return await self.call(
            "ComputerService/Keyboard", {"target": {}, action: body}, timeout=timeout
        )

    async def click(
        self,
        x: float,
        y: float,
        *,
        button: str = "left",
        count: int = 1,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """Click at x, y: pixels of this handle's latest screenshot, else
        screen points."""
        body = {"position": _point(x, y), "button": button, "count": count}
        return await self._pointer("click", body, timeout)

    async def double_click(
        self,
        x: float,
        y: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        return await self.click(x, y, count=2, timeout=timeout)

    async def right_click(
        self,
        x: float,
        y: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        return await self.click(x, y, button="right", timeout=timeout)

    async def move(
        self,
        x: float,
        y: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        return await self._pointer("move", {"position": _point(x, y)}, timeout)

    async def drag(
        self,
        from_x: float,
        from_y: float,
        to_x: float,
        to_y: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        body = {"from": _point(from_x, from_y), "to": _point(to_x, to_y)}
        return await self._pointer("drag", body, timeout)

    async def scroll(
        self,
        x: float,
        y: float,
        *,
        direction: str = "down",
        amount: int = 3,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """Scroll `amount` lines at x, y; direction is down, up, left or right."""
        if direction not in SCROLL:
            raise CuaError(
                f"direction is one of {', '.join(SCROLL)}, got {direction!r}",
                code="invalid_request",
            )
        dx, dy = SCROLL[direction]
        body = {
            "position": _point(x, y),
            "delta_x": dx * amount,
            "delta_y": dy * amount,
            "unit": "line",
        }
        return await self._pointer("scroll", body, timeout)

    async def type_text(
        self,
        text: str,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """Type text into the focused window; newlines are typed as Enter."""
        return await self._keyboard("type", {"text": text}, timeout)

    async def press_key(
        self,
        key: str,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """Press one key: a name (enter, escape, tab, f5, arrow_up, ...) or a
        single character."""
        return await self._keyboard("press", {"key": _key(key)}, timeout)

    async def hotkey(
        self,
        *keys: str,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        """Press a key chord such as `"ctrl"`, `"shift"`, `"t"`."""
        return await self._keyboard(
            "hotkey", {"keys": [_key(k) for k in keys]}, timeout
        )

    async def _signed(
        self,
        path: str,
        method: str,
        timeout: float,
    ) -> str:
        request = {
            "path": path,
            "method": method,
            "ttl": SIGNED_URL_TTL,
            "create_parents": method == "PUT",
        }
        answer = (
            await self._reach().call(
                "FilesystemService/CreateSignedUrl", request, timeout=timeout
            )
        )[0]
        return answer.required("url_path", str)

    async def upload(
        self,
        source: str | os.PathLike[str] | bytes,
        path: str,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Copy a local file (or bytes) to `path` in the Space; returns path,
        size and sha256."""
        if isinstance(source, (bytes, bytearray, memoryview)):
            data = bytes(source)
        else:

            def _read() -> bytes:
                return Path(source).expanduser().read_bytes()

            data = await asyncio.to_thread(_read)
        url = await self._signed(path, "PUT", timeout)
        status, _, body = await self._reach().request(
            "PUT",
            url,
            data,
            {"content-type": "application/octet-stream"},
            timeout=timeout,
        )
        if status not in (200, 201, 204):
            raise CuaError(
                f"upload to {path} failed: HTTP {status} {body[:200]!r}",
                code="upload_failed",
                status=status,
            )
        return (
            Record(json.loads(body))
            if body
            else Record({"path": path, "size": len(data)})
        )

    async def download(
        self,
        path: str,
        dest: str | os.PathLike[str] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> bytes | Path:
        """The bytes of `path` in the Space, or the local file written when
        `dest` is given."""
        url = await self._signed(path, "GET", timeout)
        status, _, body = await self._reach().request(
            "GET", url, read_only=True, timeout=timeout
        )
        if status != 200:
            raise CuaError(
                f"download of {path} failed: HTTP {status} {body[:200]!r}",
                code="download_failed",
                status=status,
            )
        if dest is None:
            return body

        def _write() -> Path:
            target = Path(dest).expanduser()
            target.write_bytes(body)
            return target.resolve()

        return await asyncio.to_thread(_write)

    def _owner(self) -> Computer:
        if self._computer is None:
            raise CuaError(
                f"Space {self.get('name')} was not opened from a computer",
                code="no_computer",
            )
        return self._computer

    async def start(
        self,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        return await self._owner().start(self, timeout=timeout)

    async def stop(
        self,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        return await self._owner().stop(self, timeout=timeout)

    async def remove(
        self,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        return await self._owner().remove(self, timeout=timeout)


class Computer(Record):
    """A computer's cua-spacesd: lists, creates, powers and deletes the
    Spaces it provides."""

    def __init__(self, name: str, url: str, token: str | None) -> None:
        super().__init__({"name": name, "url": url})
        self._endpoint = _host(url, token)

    def _route(self, name: str, port: int, token: str) -> None:
        known = _routes.get((self["url"], name))
        if known is None or (known.port, known.token) != (port, token):
            _routes[self["url"], name] = Endpoint(
                self["url"], token, via=self._endpoint, port=port
            )

    async def call(
        self,
        method: str,
        request: Mapping[str, object] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
        **fields: object,
    ) -> RpcResult:
        """Call any cua.env.v1 RPC on the computer itself (its own desktop,
        shell and host services)."""
        answers = await self._endpoint.call(
            method, {**(request or {}), **fields}, timeout=timeout
        )
        return (
            _record(answers[0]) if len(answers) == 1 else [_record(a) for a in answers]
        )

    async def caps(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> RpcResult:
        return await self.call("SystemService/GetCapabilities", timeout=timeout)

    def _space(self, info: Mapping[str, object]) -> Space:
        name = info.get("name")
        endpoint = _routes.get((self["url"], name)) if isinstance(name, str) else None
        public = {
            k: v for k, v in info.items() if k not in ("direct_token", "direct_port")
        }
        return Space(
            _record({**public, "computer": self["name"]}),
            endpoint=endpoint,
            computer=self,
        )

    async def spaces(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> list[Space]:
        """The Spaces this computer provides (HostSpacesService.GetHostSpaces)."""
        answer = (
            await self._endpoint.call(
                "HostSpacesService/GetHostSpaces", timeout=timeout
            )
        )[0]
        return [self._space(item) for item in answer.repeated("spaces", _Decoded)]

    def space(
        self, name: str, *, port: int | None = None, token: str | None = None
    ) -> Space:
        """A handle on Space `name`; port and token name its spacesd on this
        computer's loopback."""
        if port is not None:
            self._route(name, port, token or "")
        return self._space({"name": name, "local_space": f"local:{name}"})

    async def create(
        self,
        name: str | None = None,
        *,
        image: str = "linux",
        kind: str | None = None,
        runtime: str | None = None,
        cpus: int | None = None,
        memory_mb: int | None = None,
        disk_gb: int | None = None,
        headless: bool | None = None,
        env: Mapping[str, str] | None = None,
        timeout: float = CREATE_TIMEOUT,
    ) -> Space:
        """Create a Space on this computer, reached through its tunnel;
        returns its handle when ready."""
        request = {
            "name": name,
            "image": image,
            "kind": kind,
            "runtime": runtime,
            "cpus": cpus,
            "memory_mb": memory_mb,
            "disk_gb": disk_gb,
            "headless": headless,
            "env": env,
            "routed": True,
            "create_key": name or f"albedo-{os.urandom(6).hex()}",
        }
        answer = (
            await self._endpoint.call(
                "HostSpacesService/CreateHostSpace", request, timeout=timeout
            )
        )[0]
        made = answer.required("space", _Decoded)
        if made.get("direct_port"):
            self._route(
                made.required("name", str),
                made.required("direct_port", int),
                made.field("direct_token", str, ""),
            )
        return self._space(made)

    async def _power(
        self,
        space: Space | str,
        *,
        on: bool,
        timeout: float,
    ) -> RpcResult:
        request = {"space": _space_ref(space), "on": on}
        return await self.call(
            "HostSpacesService/SetHostSpacePower", request, timeout=timeout
        )

    async def start(
        self,
        space: Space | str,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        """Boot or resume a Space; returns its state, how it powers off, and
        a message."""
        return await self._power(space, on=True, timeout=timeout)

    async def stop(
        self,
        space: Space | str,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        """Turn a Space off, keeping its disk; returns its state, power mode
        and a message."""
        return await self._power(space, on=False, timeout=timeout)

    async def remove(
        self,
        space: Space | str,
        *,
        timeout: float = CREATE_TIMEOUT,
    ) -> RpcResult:
        """Delete a Space and its sandbox (HostSpacesService.DeleteHostSpace)."""
        ref = _space_ref(space)
        answer = await self.call(
            "HostSpacesService/DeleteHostSpace", {"space": ref}, timeout=timeout
        )
        gone = _routes.pop((self["url"], ref.removeprefix("local:")), None)
        if gone is not None:
            await gone.close()
        return answer


class Spaces:
    """Cua Spaces on computers that run cua-spacesd, over its gRPC-Web port."""

    def computer(self, target: str, *, token: str | None = None) -> Computer:
        """A computer by its name in extensions.json `cua.computers`, or by address."""
        configured = _configured()
        url = configured.get(target) or normalize_url(target)
        name = (
            target
            if target in configured
            else urllib.parse.urlsplit(url).hostname or target
        )
        found = (
            token
            or os.environ.get(token_variable(name))
            or os.environ.get("CUA_ENV_TOKEN")
        )
        return Computer(name, url, found)

    async def computers(
        self,
        *,
        timeout: float = 10.0,
    ) -> list[Computer]:
        """The configured computers, each with online, hostname, os and
        version, or its error."""

        async def probe(name: str) -> Computer:
            computer = self.computer(name)
            try:
                caps = await computer.caps(timeout=timeout)
            except Exception as error:  # noqa: BLE001 -- record any probe failure as offline computer status
                computer.update(online=False, error=str(error))
            else:
                caps = _expect(caps, Record)
                os_info = caps.get("os", {})
                computer.update(
                    online=True,
                    hostname=caps.get("hostname", ""),
                    os=os_info.get("pretty_name") or os_info.get("name", ""),
                    version=caps.get("version", ""),
                )
            return computer

        return list(await asyncio.gather(*(probe(name) for name in _configured())))

    def connect(self, url: str, *, token: str | None = None) -> Space:
        """A Space reached directly at its spacesd URL (a direct Space, or a
        computer's own desktop)."""
        address = normalize_url(url)
        endpoint = _host(address, token or os.environ.get("CUA_ENV_TOKEN"))
        return Space(
            Record(
                {
                    "name": urllib.parse.urlsplit(address).hostname,
                    "id": f"direct:{address.split('://', 1)[1]}",
                }
            ),
            endpoint=endpoint,
        )

    @override
    def __repr__(self) -> str:
        return "<cua.spaces: computers(), computer(), connect()>"

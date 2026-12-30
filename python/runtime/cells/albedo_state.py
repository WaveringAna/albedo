"""Bounded, atomic snapshots of the kernel-owned namespace and definitions."""

import contextlib
import importlib
import io
import os

# Every resting kernel checkpoints its namespace, so every kernel needs pickle.
# Imported here, it loads in the zygote and forked kernels share its pages;
# imported at the first save, each kernel paid ~200 KB of private memory.
import pickle
import sys
import types
from collections.abc import Callable, Generator, Iterator, KeysView
from pathlib import Path
from typing import Any, BinaryIO, Literal, Protocol, TypeIs, override
lazy import ast
lazy import dis
lazy import hashlib
lazy import pickletools
lazy import tempfile
lazy import threading
lazy import weakref

lazy import dill

lazy import albedo_trace

# Saved state is the session's own namespace, written by this kernel into the
# daemon's home. Loading pickle and replaying definitions share the
# transcript's trust domain.
STATE_MAX = 64 * 1024 * 1024
STATE_MAX_VALUE = 8 * 1024 * 1024
DEFINITION_MAX = 256 * 1024
DEFINITION_MAX_VALUE = 32 * 1024
# What the kernel started with; entries a cell adds (a sys.path.insert before
# an import) are saved so replayed imports find their modules again.
START_PATH = list(sys.path)


class _WriteSink(Protocol):
    def write(self, data: bytes, /) -> int: ...


class _Serialiser(Protocol):
    def dump(self, value: object, file: _WriteSink, /) -> None: ...
    def load(self, file: BinaryIO, /) -> object: ...
    def loads(self, data: bytes, /) -> object: ...


def engine() -> tuple[_Serialiser, Literal["dill", "pickle"]]:
    """Use optional dill for legacy snapshots and richer values when installed."""
    try:
        dill.settings["recurse"] = True
    except ImportError:
        return pickle, "pickle"
    else:
        return dill, "dill"


class TooLarge(Exception):
    """The value's serialisation passed the per-variable cap."""


class _Bounded:
    """A write sink that stops a serialiser once it has produced more than
    `limit` bytes, so an oversized value costs the cap, not its full size."""

    def __init__(self, limit: int) -> None:
        self.limit = limit
        self.chunks: list[bytes] = []
        self.size = 0

    def write(self, data: bytes) -> int:
        self.size += len(data)
        if self.size > self.limit:
            raise TooLarge
        self.chunks.append(bytes(data))
        return len(data)

    def getvalue(self) -> bytes:
        return b"".join(self.chunks)


def _persistent_id(
    obj: object, root: int, shared: dict[int, str] | None
) -> tuple[str, str] | None:
    if isinstance(obj, _SavingName):
        return ("albedo-name", obj.name)
    name = (shared or {}).get(id(obj)) if id(obj) != root else None
    return None if name is None else ("albedo-name", name)


class _ReferringPickle(pickle.Pickler):
    def __init__(
        self, file: _WriteSink, root: int, shared: dict[int, str] | None
    ) -> None:
        super().__init__(file)
        self._root = root
        self._shared = shared

    @override
    def persistent_id(self, obj: object) -> object:
        return _persistent_id(obj, self._root, self._shared)


def _dump_dill_referring(
    sink: _WriteSink,
    value: object,
    root: int,
    shared: dict[int, str] | None,
) -> None:
    class Referring(dill.Pickler):
        @override
        def persistent_id(self, obj: object) -> object:
            return _persistent_id(obj, root, shared)

    Referring(sink).dump(value)


def dumps_within(
    serialiser: _Serialiser,
    value: object,
    limit: int,
    shared: dict[int, str] | None = None,
) -> bytes:
    """`serialiser.dumps(value)`, or TooLarge once it passes `limit` bytes.

    `shared` names the namespace's classes and functions by id. Each value is
    saved on its own, so a reference from one to another (an instance to its
    class, a function to a helper) is saved as that name, and `loads_shared`
    binds it to the restored object: otherwise each value would carry its own
    copy, and an instance would no longer be an instance of its class's name.
    """
    sink = _Bounded(limit)
    root = id(value)
    if serialiser is pickle:
        _ReferringPickle(sink, root, shared).dump(value)
    else:
        _dump_dill_referring(sink, value, root, shared)
    return sink.getvalue()


class MissingName(Exception):
    """A saved value refers to a namespace name not restored yet."""


def _persistent_load(pid: object, namespace: dict[str, object]) -> object:
    if isinstance(pid, tuple) and len(pid) == 2 and pid[0] == "albedo-name":
        try:
            return namespace[pid[1]]
        except KeyError:
            raise MissingName(pid[1]) from None
    raise pickle.UnpicklingError(f"unknown persistent id {pid!r}")


def loads_shared(
    serialiser: _Serialiser, data: bytes, namespace: dict[str, object]
) -> object:
    """`serialiser.loads(data)`, binding names `dumps_within` saved by
    reference to what `namespace` holds; MissingName when one is not there."""
    base = getattr(serialiser, "Unpickler")  # noqa: B009

    class Resolving(base):
        def persistent_load(self, pid: object) -> object:
            return _persistent_load(pid, namespace)

    return Resolving(io.BytesIO(data)).load()


# A restore that could not preserve its input may still be followed by an
# automatic checkpoint. Retry the copy before replacing that same path.
_PENDING_ORIGINALS: dict[str, str] = {}


def preserve_original(path: str, file: BinaryIO, archive: str) -> str:
    """Publish the opened snapshot by content hash before a partial restore."""
    key = str(Path(path).resolve())
    archive_dir = Path(archive).resolve()
    _PENDING_ORIGINALS[key] = str(archive_dir)
    archive_dir.mkdir(mode=0o700, exist_ok=True, parents=True)
    digest = hashlib.sha256()
    fd, temporary = tempfile.mkstemp(dir=archive_dir, prefix=".copy-")
    try:
        with os.fdopen(fd, "wb") as out:
            while chunk := file.read(256 * 1024):
                digest.update(chunk)
                out.write(chunk)
        Path(temporary).replace(archive_dir / (digest.hexdigest() + ".state"))
    finally:
        if Path(temporary).exists():
            Path(temporary).unlink()
    del _PENDING_ORIGINALS[key]
    return digest.hexdigest()


class _Backing:
    def __init__(self, file: BinaryIO) -> None:
        self.fd = os.dup(file.fileno())

    def fileno(self) -> int:
        return self.fd

    def __del__(self) -> None:
        os.close(self.fd)


class _Slice:
    """One serialized value in an opened snapshot, retained across replacement."""

    def __init__(self, file: _Backing, offset: int, size: int) -> None:
        self.file, self.offset, self.size = file, offset, size

    def read(self) -> bytes:
        data = os.pread(self.file.fileno(), self.size, self.offset)
        if len(data) != self.size:
            raise EOFError("saved value was truncated")
        return data


# These pure-Python codecs change only the handling of bytes in `names`.
# The file remains an ordinary pickle, readable by older kernels.
_IndexBase = getattr(pickle, "_Unpickler", object)
_StreamBase = getattr(pickle, "_Pickler", object)


class _IndexedUnpickler(_IndexBase):
    dispatch: dict[object, Callable[[_IndexedUnpickler], None]] = getattr(
        _IndexBase, "dispatch", {}
    ).copy()

    def __init__(self, file: BinaryIO) -> None:
        self.file = os.fdopen(os.dup(file.fileno()), "rb")
        self.file.seek(file.tell())
        self.backing = _Backing(self.file)
        try:
            super().__init__(self.file)
        except BaseException:
            self.file.close()
            raise
        self.names: object = None

    def load(self) -> object:
        try:
            return super().load()
        finally:
            self.file.close()

    def load_empty_dictionary(self) -> None:
        is_names = len(self.metastack) == 1 and self.stack[-1:] == ["names"]
        super().load_empty_dictionary()
        if is_names:
            self.names = self.stack[-1]

    def _bytes(self, width: int) -> None:
        size = int.from_bytes(self.read(width), "little")
        container = self.metastack[-1][-1] if self.metastack else None
        if len(self.stack) >= 2 and self.stack[-2] is self.names:
            container = self.names
        if container is not self.names or self.names is None:
            self.append(self.read(size))
            return
        frame = self._unframer.current_frame
        if frame is not None and frame.tell() < len(frame.getbuffer()):
            offset = self.file.tell() - len(frame.getbuffer()) + frame.tell()
            if frame.tell() + size > len(frame.getbuffer()):
                raise pickle.UnpicklingError("saved value crosses a pickle frame")
            frame.seek(size, 1)
        else:
            offset = self.file.tell()
            self.file.seek(size, 1)
        self.append(_Slice(self.backing, offset, size))

    def load_short_binbytes(self) -> None:
        self._bytes(1)

    def load_binbytes(self) -> None:
        self._bytes(4)

    def load_binbytes8(self) -> None:
        self._bytes(8)

    dispatch[pickle.EMPTY_DICT[0]] = load_empty_dictionary
    dispatch[pickle.SHORT_BINBYTES[0]] = load_short_binbytes
    dispatch[pickle.BINBYTES[0]] = load_binbytes
    dispatch[pickle.BINBYTES8[0]] = load_binbytes8


class _StreamingPickler(_StreamBase):
    dispatch: dict[object, Callable[[_StreamingPickler, _Slice], None]] = getattr(
        _StreamBase, "dispatch", {}
    ).copy()

    def save_slice(self, value: _Slice) -> None:
        self.framer.commit_frame(force=True)
        self.framer.file_write(pickle.BINBYTES + value.size.to_bytes(4, "little"))
        offset, remaining = value.offset, value.size
        while remaining:
            chunk = os.pread(value.file.fileno(), min(256 * 1024, remaining), offset)
            if not chunk:
                raise EOFError("saved value was truncated")
            self.framer.file_write(chunk)
            offset += len(chunk)
            remaining -= len(chunk)
        self.memoize(value)

    dispatch[_Slice] = save_slice


class _SavingName:
    """A pending global read by dill while saving, encoded as an albedo-name
    reference."""

    def __init__(self, name: str) -> None:
        self.name = name


class RestoreError(RuntimeError):
    """A saved name could not be loaded at its first use."""


def _code_objects(todo: list[types.CodeType]) -> Iterator[types.CodeType]:
    while todo:
        current = todo.pop()
        yield current
        todo.extend(c for c in current.co_consts if isinstance(c, types.CodeType))


_REFLECTION = {"globals", "locals", "vars", "dir"}
_DYNAMIC = _REFLECTION | {"eval", "exec", "__main__", "__globals__"}


def _inspect_code_references(code: types.CodeType) -> tuple[set[str], bool]:
    names: set[str] = set()
    reflect = False
    for current in _code_objects([code]):
        for instruction in dis.get_instructions(current):
            if instruction.opname.startswith(
                ("LOAD_", "DELETE_")
            ) and instruction.opname not in {"LOAD_CONST", "LOAD_SMALL_INT"}:
                name = instruction.argval
                if isinstance(name, str):
                    names.add(name)
        reflect |= not _REFLECTION.isdisjoint(current.co_names)
    return names, reflect


def _functions(value: object) -> Iterator[types.FunctionType]:
    members = vars(value).values() if isinstance(value, type) else (value,)
    for member in members:
        if isinstance(member, property):
            targets = (member.fget, member.fset, member.fdel)
        elif isinstance(member, (staticmethod, classmethod, types.MethodType)):
            targets = (member.__func__,)
        else:
            targets = (member,)
        for target in targets:
            if isinstance(target, types.FunctionType):
                yield target


class LazyNamespace(dict[str, object]):
    """A namespace whose missing names can still live in a snapshot."""

    def __init__(self, initial: dict[str, object] | None = None) -> None:
        super().__init__(initial or {})
        self.cell_number = 0
        self.last_used: dict[str, int] = {}
        self.pending: dict[str, _Slice | bytes | str] = {}
        self.failures: dict[str, str] = {}
        self.replayed: dict[str, object] = {}
        self.loading: set[str] = set()
        self.lock: threading.RLock | None = None
        self.saving: threading.local | None = None
        self.serialiser: _Serialiser | None = None
        self._prepared: (
            weakref.WeakKeyDictionary[types.CodeType, tuple[set[str], bool]] | None
        ) = None
        self._global_codes: weakref.WeakSet[types.CodeType] | None = None

    def reset_lazy(self, serialiser: _Serialiser) -> None:
        self.lock = threading.RLock()
        self.saving = threading.local()
        self.serialiser = serialiser
        self._prepared = weakref.WeakKeyDictionary()
        self._global_codes = weakref.WeakSet()
        self.pending.clear()
        self.failures.clear()
        self.replayed.clear()

    def descriptors(self) -> set[int]:
        """Descriptors of the snapshots unread values are still read from."""
        return {
            entry.file.fileno()
            for entry in list(self.pending.values())
            if isinstance(entry, _Slice)
        }

    def _load_pending_entry(self, entry: str | bytes | _Slice) -> object:
        if isinstance(entry, str):
            return importlib.import_module(entry)
        blob = entry.read() if isinstance(entry, _Slice) else entry
        assert self.serialiser is not None
        return loads_shared(self.serialiser, blob, self)

    def __missing__(self, name: str) -> object:
        if self.lock is None:
            raise KeyError(name)
        with self.lock:
            if dict.__contains__(self, name):
                return dict.__getitem__(self, name)
            if name not in self.pending:
                raise KeyError(name)
            if (
                self.saving is not None
                and getattr(self.saving, "active", False)
                and not self.loading
                and sys._getframe(1).f_globals.get("__name__")  # noqa: SLF001 -- CPython frame inspection
                in {"dill.detect", "dill._dill"}
            ):
                return _SavingName(name)
            if name in self.loading:
                if name in self.replayed:
                    return self.replayed[name]
                raise RestoreError(
                    f"could not restore {name!r}: cyclic saved reference"
                )
            self.loading.add(name)
            entry = self.pending[name]
            try:
                value = self._load_pending_entry(entry)
            except BaseException as error:
                if name in self.replayed:
                    value = self.replayed[name]
                else:
                    reason = f"{type(error).__name__}: {error}"[:200]
                    self.failures[name] = reason
                    raise RestoreError(
                        f"could not restore {name!r}: {reason}"
                    ) from error
            finally:
                self.loading.remove(name)
                self.pending.pop(name, None)
            if not dict.__contains__(self, name):
                dict.__setitem__(self, name, value)
            self.replayed.pop(name, None)
            self.prepare_globals(value)
            return dict.__getitem__(self, name)

    @override
    def __setitem__(self, name: str, value: object, /) -> None:
        if self.lock is None:
            super().__setitem__(name, value)
            return
        with self.lock:
            self.pending.pop(name, None)
            self.failures.pop(name, None)
            self.replayed.pop(name, None)
            super().__setitem__(name, value)
            self.prepare_globals(value)

    @override
    def __delitem__(self, name: str, /) -> None:
        if self.lock is None:
            super().__delitem__(name)
            return
        with self.lock:
            if name in self.pending:
                self[name]
            super().__delitem__(name)
            self.failures.pop(name, None)
            self.replayed.pop(name, None)

    @override
    def __contains__(self, name: object) -> bool:
        return dict.__contains__(self, name) or name in self.pending

    @override
    def keys(self) -> Any:
        return KeysView(self)

    @override
    def __iter__(self) -> Iterator[str]:
        return iter(dict.fromkeys(dict.keys(self)) | dict.fromkeys(self.pending))

    @override
    def __len__(self) -> int:
        return dict.__len__(self) + len(self.pending.keys() - dict.keys(self))

    @override
    def items(self) -> Any:
        self.materialise()
        return dict.items(self)

    @override
    def values(self) -> Any:
        self.materialise()
        return dict.values(self)

    @override
    def copy(self) -> dict[str, object]:
        self.materialise()
        return dict.copy(self)

    @override
    def __repr__(self) -> str:
        self.materialise()
        return dict.__repr__(self)

    @override
    def get(self, key: object, default: object = None) -> object:
        if not isinstance(key, str):
            return default
        try:
            return self[key]
        except KeyError:
            return default

    def materialise(self) -> None:
        for name in list(self.pending):
            self[name]

    def _cell_names(self, todo: list[types.CodeType]) -> set[str] | None:
        names: set[str] = set()
        for code in _code_objects(todo):
            if not _DYNAMIC.isdisjoint(code.co_names):
                return None
            for name in code.co_names:
                if name in names:
                    continue
                names.add(name)
                helper = dict.get(self, name)
                if type(helper) is types.FunctionType and helper.__globals__ is self:
                    todo.append(helper.__code__)
        return names

    def helper_globals(self) -> set[str] | None:
        """Even an old helper can need a global again on its next call."""
        return self._cell_names(
            [
                helper.__code__
                for value in dict.values(self)
                for helper in _functions(value)
                if helper.__globals__ is self
            ]
        )

    @contextlib.contextmanager
    def running_cell(
        self, prefix: types.CodeType, suffix: types.CodeType | None
    ) -> Generator[None]:
        parts = [prefix] if suffix is None else [prefix, suffix]
        self.prepare(*parts)
        self.cell_number += 1
        names = self._cell_names(parts)
        self.last_used.update(
            dict.fromkeys(self if names is None else names, self.cell_number)
        )
        try:
            yield
        finally:
            if names is None:
                self.last_used = dict.fromkeys(self, self.cell_number)
            else:
                for name in names:
                    if name not in self:
                        self.last_used.pop(name, None)

    def prepare(self, *parts: types.CodeType) -> None:
        if not self.pending or self._prepared is None:
            return
        reflect = False
        for code in parts:
            prepared = self._prepared.get(code)
            if prepared is None:
                prepared = _inspect_code_references(code)
                self._prepared[code] = prepared
            names, reflects = prepared
            reflect |= reflects
            self.prepare_global_code(code)
            for name in names & self.pending.keys():
                self[name]
        if reflect:
            for name in list(self.pending):
                with contextlib.suppress(RestoreError):
                    self.get(name)

    def prepare_global_code(self, code: types.CodeType) -> None:
        if not self.pending or self._global_codes is None or code in self._global_codes:
            return
        self._global_codes.add(code)
        for instruction in dis.get_instructions(code):
            if (
                instruction.opname in {"STORE_GLOBAL", "DELETE_GLOBAL"}
                and instruction.argval in self.pending
            ):
                self[instruction.argval]
        for constant in code.co_consts:
            if isinstance(constant, types.CodeType):
                self.prepare_global_code(constant)

    def prepare_globals(self, value: object) -> None:
        if self.pending:
            for helper in _functions(value):
                self.prepare_global_code(helper.__code__)

    def reconcile(self) -> None:
        # CPython STORE_GLOBAL writes directly into the dict, bypassing __setitem__.
        for name in self.pending.keys() & dict.keys(self):
            self.pending.pop(name, None)

    def cold_values(
        self, definitions: dict[str, str], *, discard: tuple[str, ...] | None = None
    ) -> dict[str, int]:
        """Return saved sizes without decoding values. Only discard explicit names."""
        if self.lock is None:
            return {}
        with self.lock:
            names = self.pending.keys() if discard is None else discard
            live = dict.keys(self)
            sizes = {
                name: _size(entry)
                for name in names
                if isinstance(entry := self.pending.get(name), (bytes, _Slice))
                and name not in live
                and name not in self.loading
                and name not in self.replayed
                and name not in definitions
            }
            if discard is not None:
                for name in sizes:
                    del self.pending[name]
                    self.last_used.pop(name, None)
            return sizes

    def dump_value(
        self,
        serialiser: _Serialiser,
        value: object,
        shared: dict[int, str],
    ) -> bytes:
        if self.saving is not None:
            self.saving.active = True
        try:
            return dumps_within(serialiser, value, STATE_MAX_VALUE, shared)
        finally:
            if self.saving is not None:
                self.saving.active = False

    def _defer_import(self, statement: object) -> bool:
        if not isinstance(statement, (ast.Import, ast.ImportFrom)):
            return False
        # import http.server binds http, but loading http alone won't load server.
        names = {alias.asname or alias.name for alias in statement.names}
        return all(isinstance(self.pending.get(n), str) for n in names)

    def _run_lazy_statement(
        self,
        tree: ast.Module,
        pending_class: bytes | _Slice | str | None,
        loaded_classes: dict[str, object],
    ) -> None:
        statement = tree.body[0] if len(tree.body) == 1 else None
        if not self._defer_import(statement):
            code = compile(tree, "<albedo:state>", "exec")
            self.prepare_global_code(code)
            exec(code, self)  # noqa: S102  # replays trusted kernel definition source
        if pending_class is not None and isinstance(statement, ast.ClassDef):
            self.replayed[statement.name] = self[statement.name]
            dict.pop(self, statement.name)
            self.pending[statement.name] = pending_class
        dict.update(self, loaded_classes)

    def _replay_lazy_definition(self, name: str, source: str) -> str | None:
        loaded_classes: dict[str, object] = {
            n: v for n, v in dict.items(self) if isinstance(v, type)
        }
        pending_class: bytes | _Slice | str | None = None
        try:
            tree = ast.parse(source)
            statement = tree.body[0] if len(tree.body) == 1 else None
            pending_class = (
                self.pending.pop(statement.name, None)
                if isinstance(statement, ast.ClassDef)
                else None
            )
            self._run_lazy_statement(tree, pending_class, loaded_classes)
        except BaseException as error:  # noqa: BLE001 -- restore pending entry and return error on lazy replay failure
            if pending_class is not None:
                self.pending[name] = pending_class
            return f"{type(error).__name__}: {error}"[:200]
        return None

    def restore_lazy(
        self,
        saved: dict[str, object],
        definitions: dict[str, str],
        serialiser: _Serialiser,
        kind: str,
    ) -> dict[str, object]:
        self.reset_lazy(serialiser)
        self.pending.update(_entries(saved, "names", (_Slice, bytes)))
        self.pending.update(_entries(saved, "modules", str))
        available = set(self.pending)
        failed: list[dict[str, str]] = []
        defs: list[str] = []
        for name, source in _saved_definitions(saved):
            reason = self._replay_lazy_definition(name, source)
            if reason is not None:
                failed.append(_failure(name, reason))
                continue
            _record_definition(definitions, name, source)
            available.add(name)
            defs.append(name)
        self.reconcile()
        _restore_cwd(saved)
        return {
            "restored": sorted(available - self.failures.keys()),
            "lazy": sorted(self.pending),
            "defs": defs,
            "failed": failed + [_failure(n, r) for n, r in self.failures.items()],
            "skipped": saved.get("skipped", []),
            "engine": kind,
        }


def _codec_fallback(
    log: Callable[[str], None] | None, operation: str, error: BaseException
) -> None:
    if log is not None:
        failure = type(error).__name__
        if error.args and type(error.args[0]) is str:
            failure += f": {error.args[0][:400]}"
        log(f"kernel state {operation} fell back to standard pickle: {failure}"[:400])


def _size(entry: bytes | _Slice) -> int:
    return entry.size if isinstance(entry, _Slice) else len(entry)


def _failure(name: str, error: BaseException | str) -> dict[str, str]:
    """A name a save or restore could not keep, and why."""
    reason = error if isinstance(error, str) else f"{type(error).__name__}: {error}"
    return {"name": name, "reason": reason[:200]}


def _entries[T](
    saved: dict[str, object], key: str, kind: type[T] | tuple[type[T], ...]
) -> dict[str, T]:
    """The str-keyed entries of a saved mapping whose values are `kind`."""
    raw = saved.get(key, {})
    if not isinstance(raw, dict):
        return {}
    return {n: v for n, v in raw.items() if isinstance(n, str) and isinstance(v, kind)}


class _Saving:
    """What one save keeps: values by name within STATE_MAX in all, modules by
    import name, and the names it skipped with why."""

    def __init__(
        self,
        namespace: dict[str, object],
        definitions: dict[str, str],
        injected: set[str],
    ) -> None:
        self.namespace, self.definitions = namespace, definitions
        self.serialiser, self.kind = engine()
        self.payload: dict[str, bytes | _Slice] = {}
        self.modules: dict[str, str] = {}
        self.skipped: list[dict[str, str]] = []
        if isinstance(namespace, LazyNamespace):
            namespace.reconcile()
            self.skipped.extend(_failure(n, r) for n, r in namespace.failures.items())
            for name, entry in namespace.pending.items():
                if name.startswith("_") or name in injected:
                    continue
                if isinstance(entry, str):
                    self.modules[name] = entry
                else:
                    self.payload[name] = entry
        self.total = sum(map(_size, self.payload.values()))

    def _dump(self, value: object, shared: dict[int, str]) -> bytes:
        if isinstance(self.namespace, LazyNamespace):
            return self.namespace.dump_value(self.serialiser, value, shared)
        return dumps_within(self.serialiser, value, STATE_MAX_VALUE, shared)

    def save(self, name: str, value: object, shared: dict[int, str]) -> None:
        if isinstance(value, types.ModuleType):
            # A module cannot be pickled; its import name is enough to bind it again.
            self.modules[name] = value.__name__
            return
        replayed = name in self.definitions and isinstance(
            value, (types.FunctionType, type)
        )
        if replayed and self.kind == "pickle":
            return
        try:
            blob = self._dump(value, shared)
        except BaseException as error:  # noqa: BLE001 -- skip unserializable user value and record reason
            if not replayed:
                cap = f"over the {STATE_MAX_VALUE}-byte per-variable cap"
                self.skipped.append(
                    _failure(name, cap if isinstance(error, TooLarge) else error)
                )
            return
        if self.total + len(blob) > STATE_MAX:
            if not replayed:
                self.skipped.append(_failure(name, "saved state is full"))
            return
        self.payload[name] = blob
        self.total += len(blob)


def _collect_definitions(
    definitions: dict[str, str],
    skipped: list[dict[str, str]],
) -> list[dict[str, str]]:
    saved_definitions: list[dict[str, str]] = []
    definition_bytes = 0
    for name, source in definitions.items():
        size = len(source.encode("utf-8"))
        if size > DEFINITION_MAX_VALUE:
            cap = f"per-definition cap is {DEFINITION_MAX_VALUE}"
            skipped.append(_failure(name, f"definition is {size} bytes; {cap}"))
        elif definition_bytes + size > DEFINITION_MAX:
            skipped.append(_failure(name, "definitions are over the total source cap"))
        else:
            saved_definitions.append({"name": name, "source": source})
            definition_bytes += size
    return saved_definitions


def _dump_snapshot_file(
    file: BinaryIO,
    snapshot: dict[str, object],
    payload: dict[str, bytes | _Slice],
    log: Callable[[str], None] | None,
) -> None:
    try:
        _StreamingPickler(file).dump(snapshot)
    except BaseException as error:  # noqa: BLE001 -- fall back to standard pickle when streaming save fails
        _codec_fallback(log, "streamed save", error)
        snapshot["names"] = {
            name: value.read() if isinstance(value, _Slice) else value
            for name, value in payload.items()
        }
        file.seek(0)
        file.truncate()
        pickle.dump(snapshot, file)


def _write_snapshot_atomic(
    path: str,
    snapshot: dict[str, object],
    payload: dict[str, bytes | _Slice],
    log: Callable[[str], None] | None,
) -> None:
    target = Path(path)
    directory = target.parent
    if archive := _PENDING_ORIGINALS.get(str(target.resolve())):
        with target.open("rb") as original:
            preserve_original(path, original, archive)
    directory.mkdir(exist_ok=True, parents=True)
    handle, temporary = tempfile.mkstemp(dir=directory, prefix=target.name + ".")
    try:
        with os.fdopen(handle, "wb") as file:
            _dump_snapshot_file(file, snapshot, payload, log)
        Path(temporary).replace(path)
    except BaseException:
        Path(temporary).unlink()
        raise


def _write_snapshot(
    path: str,
    snapshot: dict[str, object],
    payload: dict[str, bytes | _Slice],
    log: Callable[[str], None] | None,
) -> str | None:
    try:
        with albedo_trace.undiffed():
            _write_snapshot_atomic(path, snapshot, payload, log)
    except OSError as error:
        return f"could not write saved state: {error}"
    return None


def save_state(
    path: str,
    namespace: dict[str, object],
    definitions: dict[str, str],
    injected: set[str],
    kernel: object = None,
    *,
    log: Callable[[str], None] | None = None,
) -> dict[str, object]:
    """Serialise values and readable top-level definitions within fixed caps.
    `kernel` is the kernel's own state (retained output, the job book), saved
    as it is and handed back to load_state's `restore_kernel`."""
    saving = _Saving(namespace, definitions, injected)
    shared = {
        id(v): n
        for n, v in list(dict.items(namespace))
        if not n.startswith("_")
        and n not in injected
        and isinstance(v, (types.FunctionType, type))
    }
    for name in list(dict.keys(namespace)):
        if name.startswith("_") or name in injected:
            continue
        if (value := dict.get(namespace, name, injected)) is not injected:
            saving.save(name, value, shared)
    payload, modules, skipped = saving.payload, saving.modules, saving.skipped
    saved_definitions = _collect_definitions(definitions, skipped)
    try:
        cwd: str | None = str(Path.cwd())
    except FileNotFoundError:
        # The workspace was removed under the kernel; a restore keeps its own.
        cwd = None
    snapshot: dict[str, object] = {
        # Keep this first so restore can select a decoder before
        # loading plugin state.
        "writer_python": sys.implementation.cache_tag,
        "cwd": cwd,
        "path": [
            entry
            for entry in sys.path
            if isinstance(entry, str) and entry not in START_PATH
        ],
        "modules": modules,
        "names": payload,
        "definitions": saved_definitions,
        "kernel": kernel,
        "skipped": skipped,
    }
    names = set(payload) | set(modules) | {item["name"] for item in saved_definitions}
    if isinstance(namespace, LazyNamespace):
        snapshot["cell_number"] = namespace.cell_number
        snapshot["last_used"] = {
            n: namespace.last_used[n] for n in names if n in namespace.last_used
        }
    if (error := _write_snapshot(path, snapshot, payload, log)) is not None:
        return {"error": error}
    largest = [(n, _size(v)) for n, v in payload.items() if _size(v) >= 64 * 1024]
    largest.sort(key=lambda item: item[1], reverse=True)
    return {
        "saved": sorted(names),
        "defs": [item["name"] for item in saved_definitions],
        "skipped": skipped,
        "largest": [{"name": name, "bytes": size} for name, size in largest[:5]],
        "bytes": saving.total,
        "engine": saving.kind,
    }


def snapshot_writer(file: BinaryIO) -> str | None:
    """Read the writer's first dict key without executing the snapshot."""
    prefix = file.read(128)
    file.seek(0)
    # save_state uses the default binary pickle protocol. Only its leading
    # dictionary/key/value instructions can identify a compatible writer.
    operations = (
        (op.name, arg)
        for op, arg, _ in pickletools.genops(prefix)
        if op.name not in {"PROTO", "FRAME", "MEMOIZE", "MARK"}
    )
    try:
        if next(operations) != ("EMPTY_DICT", None):
            return None
        if next(operations) != ("SHORT_BINUNICODE", "writer_python"):
            return None
        opcode, tag = next(operations)
    except StopIteration, ValueError:
        return None
    return tag if opcode == "SHORT_BINUNICODE" and isinstance(tag, str) else None


class IncompatibleValue(pickle.UnpicklingError):
    """A foreign or unknown writer used an interpreter-specific encoding."""


def _portable_type(name: str) -> type:
    # dill records some builtin data constructors through its _load_type
    # reducer. Resolve these here without calling that open-ended resolver.
    if name == "complex":
        return complex
    if name == "bytearray":
        return bytearray
    raise IncompatibleValue(f"unsupported serialized type {name}")


class _PortableUnpickler(pickle.Unpickler):  # noqa: S301  # restricted Unpickler for local kernel snapshots
    @override
    def find_class(self, module: str, name: str) -> object:
        if module == "builtins" and name in {"complex", "bytearray"}:
            return _portable_type(name)
        if (module, name) == ("dill._dill", "_load_type"):
            return _portable_type
        raise IncompatibleValue(f"requires {module}.{name}")

    @override
    def persistent_load(self, pid: object) -> object:
        # A class or function saved by name: interpreter-specific, as they are.
        raise IncompatibleValue(f"refers to {pid!r}")


def _load_portable(file: BinaryIO) -> object:
    # EXT opcodes can fetch previously cached globals without find_class.
    for opcode, _, _ in pickletools.genops(file):
        if opcode.name in {"EXT1", "EXT2", "EXT4"}:
            raise IncompatibleValue("requires a registered pickle extension")
    file.seek(0)
    return _PortableUnpickler(file).load()


def _is_str_key_dict(value: object) -> TypeIs[dict[str, object]]:
    return isinstance(value, dict) and all(isinstance(k, str) for k in value)


def _read_snapshot(
    path: str,
    namespace: dict[str, object],
    archive: str | None,
    log: Callable[[str], None] | None,
) -> tuple[dict[str, object], str | None, bool, str | None]:
    original = None
    with Path(path).open("rb") as file:
        writer = snapshot_writer(file)
        compatible = writer is not None and writer == sys.implementation.cache_tag
        if compatible:
            loaded = False
            raw: object = None
            if isinstance(namespace, LazyNamespace):
                try:
                    raw = _IndexedUnpickler(file).load()
                    loaded = True
                except BaseException as error:  # noqa: BLE001 -- fall back to standard pickle when indexed restore fails
                    _codec_fallback(log, "indexed restore", error)
                    file.seek(0)
            if not loaded:
                raw = pickle.load(file)  # noqa: S301  # deserializes trusted local kernel snapshot
        else:
            original = preserve_original(path, file, archive or path + ".originals")
            file.seek(0)
            raw = _load_portable(file)
    if not _is_str_key_dict(raw):
        raise pickle.UnpicklingError("saved state is not a mapping")
    return raw, writer, compatible, original


class _Restoring:
    """One eager restore: values a foreign writer saved, or any saved values
    restored into a plain dict, with what came back and what failed."""

    def __init__(
        self,
        namespace: dict[str, object],
        serialiser: _Serialiser,
        *,
        compatible: bool,
        writer: str | None,
    ) -> None:
        self.namespace, self.serialiser = namespace, serialiser
        self.compatible, self.writer = compatible, writer
        self.restored: list[str] = []
        self.failed: list[dict[str, str]] = []
        self.values: dict[str, object] = {}  # the values loaded, by name
        self.deferred: list[tuple[str, bytes]] = []
        self.incompatible: dict[str, str] = {}

    def import_modules(self, saved: dict[str, object]) -> None:
        for name, module in _entries(saved, "modules", str).items():
            try:
                self.namespace[name] = importlib.import_module(module)
            except BaseException as error:  # noqa: BLE001 -- record failed module import and continue restoring
                self.failed.append(_failure(name, error))
            else:
                self.restored.append(name)

    def _decode(self, blob: bytes) -> object:
        if self.compatible:
            return loads_shared(self.serialiser, blob, self.namespace)
        return _load_portable(io.BytesIO(blob))

    def _load(self, name: str, blob: bytes) -> bool:
        """Loads one value; False when it names a saved value not loaded yet."""
        try:
            self.namespace[name] = self._decode(blob)
        except MissingName:
            return False
        except IncompatibleValue as error:
            reason = f"snapshot writer {self.writer or 'unknown'}: {error}"
            self.incompatible[name] = reason[:200]
        except AttributeError as error:
            if self.compatible:
                self.deferred.append((name, blob))
            else:
                self.failed.append(_failure(name, str(error)))
        except BaseException as error:  # noqa: BLE001 -- record failed value unpickle and continue restoring
            self.failed.append(_failure(name, error))
        else:
            self.restored.append(name)
            self.values[name] = self.namespace[name]
        return True

    def _finish(self, before_replay: dict[str, object]) -> None:
        for name, blob in self.deferred:
            try:
                self.namespace[name] = loads_shared(
                    self.serialiser, blob, self.namespace
                )
            except BaseException as error:  # noqa: BLE001 -- record failed deferred unpickle and continue restoring
                self.failed.append(_failure(name, error))
            else:
                self.restored.append(name)
        for name, reason in self.incompatible.items():
            if name in self.namespace and (
                name not in before_replay
                or self.namespace[name] is not before_replay[name]
            ):
                self.restored.append(name)
            else:
                self.failed.append(_failure(name, reason))

    def restore(
        self, saved: dict[str, object], definitions: dict[str, str], kind: str
    ) -> dict[str, object]:
        namespace = self.namespace
        waiting = list(_entries(saved, "names", bytes).items())
        while waiting:
            # A value naming another saved value loads after it.
            missing = [(n, blob) for n, blob in waiting if not self._load(n, blob)]
            if len(missing) == len(waiting):
                # What they name never loaded; replayed definitions may supply it.
                self.deferred.extend(missing)
                break
            waiting = missing
        # A single captured import may bind more names than its definition key.
        # A pre-existing binding is not evidence that replay recovered a value.
        before = {n: namespace[n] for n in self.incompatible if n in namespace}
        defs = _replay_definitions(
            saved, namespace, definitions, self.restored, self.failed
        )
        # Replay rebinds a class's name to a new class; the instances restored
        # above belong to the loaded one. A replayed function keeps the replay:
        # its globals are the live namespace, not the copy saved with it.
        namespace.update({n: v for n, v in self.values.items() if isinstance(v, type)})
        self._finish(before)
        _restore_cwd(saved)
        return {
            "restored": sorted(set(self.restored)),
            "defs": defs,
            "failed": self.failed,
            # What the save could not keep is as lost as what fails to load.
            "skipped": saved.get("skipped", []),
            "engine": kind,
        }


def _saved_definitions(saved: dict[str, object]) -> list[tuple[str, str]]:
    raw_defs = saved.get("definitions", [])
    if not isinstance(raw_defs, list):
        return []
    found: list[tuple[str, str]] = []
    for item in raw_defs:
        if not isinstance(item, dict):
            continue
        name, source = item.get("name"), item.get("source")
        if isinstance(name, str) and isinstance(source, str):
            found.append((name, source))
    return found


def _record_definition(definitions: dict[str, str], name: str, source: str) -> None:
    if source in definitions.values():
        return
    key = name
    while key in definitions:
        key += "#2"
    definitions[key] = source


def _replay_definitions(
    saved: dict[str, object],
    namespace: dict[str, object],
    definitions: dict[str, str],
    restored: list[str],
    failed: list[dict[str, str]],
) -> list[str]:
    defs: list[str] = []
    for name, source in _saved_definitions(saved):
        try:
            exec(  # noqa: S102  # replays trusted kernel definition source
                compile(source, "<albedo:state>", "exec"), namespace
            )
        except BaseException as error:  # noqa: BLE001 -- record failed definition replay and continue restoring
            failed.append(_failure(name, error))
        else:
            _record_definition(definitions, name, source)
            if name not in restored:
                restored.append(name)
            defs.append(name)
    return defs


def _restore_sys_path(saved: dict[str, object]) -> None:
    raw_path = saved.get("path", [])
    if isinstance(raw_path, list):
        for entry in reversed(raw_path):
            if isinstance(entry, str) and entry not in sys.path:
                sys.path.insert(0, entry)


def _restore_cwd(saved: dict[str, object]) -> None:
    directory = saved.get("cwd")
    if isinstance(directory, str) and Path(directory).is_dir():
        os.chdir(directory)


def load_state(
    path: str,
    namespace: dict[str, object],
    definitions: dict[str, str],
    restore_kernel: Callable[[object], list[str]] | None = None,
    *,
    archive: str | None = None,
    log: Callable[[str], None] | None = None,
) -> dict[str, object]:
    """Restore kernel state and definitions, deferring matching-writer values
    until use."""
    try:
        saved, writer, compatible, original = _read_snapshot(
            path, namespace, archive, log
        )
    except FileNotFoundError:
        return {"restored": [], "defs": [], "failed": [], "error": "no saved state"}
    except BaseException as error:  # noqa: BLE001 -- report unreadable saved state without crashing kernel startup
        return {
            "restored": [],
            "defs": [],
            "failed": [],
            "error": f"unreadable saved state: {type(error).__name__}: {error}"[:300],
        }
    serialiser, kind = engine()
    _restore_sys_path(saved)
    eager = _Restoring(namespace, serialiser, compatible=compatible, writer=writer)
    lazy = namespace if isinstance(namespace, LazyNamespace) and compatible else None
    if lazy is None:
        eager.import_modules(saved)
    # Retained output and job book channels that did not come back; absent
    # when the state predates saving them.
    output_lost: list[str] | None = None
    if restore_kernel is not None and saved.get("kernel") is not None:
        try:
            output_lost = restore_kernel(saved["kernel"])
        except BaseException as error:  # noqa: BLE001 -- record kernel state restore failure without aborting namespace restore
            output_lost = [f"<kernel> {type(error).__name__}: {error}"[:200]]
    result = (
        eager.restore(saved, definitions, kind)
        if lazy is None
        else lazy.restore_lazy(saved, definitions, serialiser, kind)
    )
    if isinstance(namespace, LazyNamespace):
        number = saved.get("cell_number")
        namespace.cell_number = number if isinstance(number, int) else 0
        used = _entries(saved, "last_used", int)
        namespace.last_used = {n: used.get(n, namespace.cell_number) for n in namespace}
    if original is not None:
        result["original_sha256"] = original
    if output_lost is not None:
        result["output_lost"] = output_lost
    return result

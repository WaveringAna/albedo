"""Lazy snapshots must behave like eagerly restored names,
without decoding cold values."""

import concurrent.futures
import io
import os
import pickle
import sys
import tempfile
import threading
import types
from pathlib import Path
from typing import Any, Never
from unittest.mock import patch

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_state as state
import hypothesis_profiles
from kernel_owner_support import Kernel

DEFINITIONS = {
    "earlier": "def earlier():\n    return a",
    "reflect": (
        "def reflect():\n"
        "    return sorted(k for k in globals() if k in ('a', 'b', 'c'))"
    ),
    "erase": "def erase():\n    global c\n    del c",
}


class Snapshot:
    """One session.state file and the namespaces saved to and loaded from it."""

    def __init__(self, directory: Path) -> None:
        self.path = str(directory / "session.state")

    def save(
        self, values: dict[str, Any], definitions: dict[str, str] | None = None
    ) -> dict[str, Any]:
        report = state.save_state(self.path, values, definitions or {}, set())
        assert "error" not in report
        return report

    def load(self, lazy: bool = True) -> tuple[Any, dict[str, str], dict[str, Any]]:
        namespace: dict[str, object] = (
            state.LazyNamespace({"__name__": "__main__"})
            if lazy
            else {"__name__": "__main__"}
        )
        definitions: dict[str, str] = {}
        report = state.load_state(self.path, namespace, definitions)
        assert "error" not in report
        assert report["failed"] == [], report
        return namespace, definitions, report


def _load_pickle(stream: Any) -> Any:
    return pickle.load(stream)  # noqa: S301


def _unpickle(data: bytes) -> Any:
    return _load_pickle(io.BytesIO(data))


def _read_snapshot(path: str) -> Any:
    return _unpickle(Path(path).read_bytes())


def execute(
    namespace: dict[str, Any], source: str, *, prepare: bool = True
) -> tuple[str, Any]:
    code = compile(source, "<model-cell>", "exec")
    try:
        if prepare and isinstance(namespace, state.LazyNamespace):
            namespace.prepare(code)
        exec(code, namespace)  # noqa: S102
        return "ok", namespace.get("_result")
    except (NameError, KeyError) as error:
        return type(error).__name__, None
    finally:
        if prepare and isinstance(namespace, state.LazyNamespace):
            namespace.reconcile()


@settings(max_examples=hypothesis_profiles.cases(50))
@given(
    st.lists(
        st.tuples(
            st.sampled_from(
                [
                    "read",
                    "write",
                    "delete",
                    "alias",
                    "reflect",
                    "earlier",
                    "erase",
                    "eval",
                    "exec",
                ]
            ),
            st.sampled_from(["a", "b", "c"]),
            st.integers(-9, 9),
        ),
        min_size=1,
        max_size=20,
    )
)
def test_generated_cells_match_eager_restore(
    operations: list[tuple[str, str, int]],
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        snap = Snapshot(Path(directory))
        initial = {"__name__": "__main__", "a": 1, "b": [2], "c": 3}
        for source in DEFINITIONS.values():
            execute(initial, source)
        snap.save(initial, DEFINITIONS)
        eager, _, _ = snap.load(False)
        lazy, definitions, _ = snap.load()
        for action, name, number in operations:
            code = {
                "read": f"_result = {name}",
                "write": f"{name} = {number}; _result = None",
                "delete": f"del {name}; _result = None",
                "alias": f"b = {name}; _result = b",
                "reflect": "_result = reflect()",
                "earlier": "_result = earlier()",
                "erase": "erase(); _result = None",
                "eval": f"_result = eval({name!r})",
                "exec": f"exec({(name + ' = ' + str(number))!r}); _result = None",
            }[action]
            assert execute(lazy, code) == execute(eager, code), operations
        # A store-only binding and a deletion must survive the next snapshot.
        snap.save(lazy, definitions)
        again, _, _ = snap.load()
        for name in ("a", "b", "c"):
            assert (name in again) == (name in eager), operations
            if name in eager:
                assert again[name] == eager[name], operations


def test_cell_ages_follow_helpers_across_restore(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": 1, "data": 2})
    namespace, _, _ = snap.load()
    assert namespace.last_used["cold"] == namespace.cell_number == 0
    helpers = {
        "a": "def a(n): return b(n)",
        "b": "def b(n): return a(n - 1) if n else data",
    }
    first = compile("x = y = 1", "", "exec")
    with namespace.running_cell(first, None):
        exec(first, namespace)  # noqa: S102
    snap.save(namespace, helpers)
    namespace, _, _ = snap.load()
    prefix = compile("x = 3; del y", "", "exec")
    suffix = compile("(lambda: a(1))()", "", "eval")
    with namespace.running_cell(prefix, suffix):
        exec(prefix, namespace)  # noqa: S102
        assert eval(suffix, namespace) == 2  # noqa: S307
    assert namespace.cell_number == 2
    assert namespace.last_used["x"] == namespace.last_used["data"] == 2
    assert "y" not in namespace.last_used
    assert namespace.last_used["cold"] == 0
    assert "cold" in namespace.pending
    with namespace.running_cell(compile("eval('x')", "", "exec"), None):
        assert namespace.last_used["cold"] == 3


def test_untouched_bytes_survive_repeated_replacement_without_decoding(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": bytes(1024 * 1024), "small": 3})
    original = _read_snapshot(snap.path)["names"]["cold"]
    namespace, _, report = snap.load()
    assert report["lazy"] == ["cold", "small"]
    assert "cold" not in dict.keys(namespace)
    with patch.object(
        state, "loads_shared", side_effect=AssertionError("decoded a cold value")
    ):
        for _ in range(3):
            snap.save(namespace)
    reloaded = _read_snapshot(snap.path)
    assert reloaded["names"]["cold"] == original
    assert len(namespace["cold"]) == 1024 * 1024


def test_full_snapshot_keeps_helpers_by_source(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    definitions = {"helper": "def helper(): return 42"}
    namespace = {"__name__": "__main__", "scratch": 1}
    execute(namespace, definitions["helper"])
    with patch.object(state, "STATE_MAX", 0):
        saved = snap.save(namespace, definitions)
        restored, definitions, report = snap.load()
        assert restored["helper"]() == 42
        assert "scratch" not in restored
        assert (
            saved["skipped"]
            == report["skipped"]
            == [{"name": "scratch", "reason": "saved state is full"}]
        )
        assert snap.save(restored, definitions)["skipped"] == []


def test_saving_a_replayed_function_keeps_its_cold_global_lazy(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    definitions = {"read_cold": "def read_cold():\n    return cold"}
    initial = {"__name__": "__main__", "cold": bytes(100000)}
    execute(initial, definitions["read_cold"])
    snap.save(initial, definitions)
    namespace, definitions, _ = snap.load()
    with patch.object(
        state, "loads_shared", side_effect=AssertionError("decoded a cold global")
    ):
        snap.save(namespace, definitions)
    assert "cold" in namespace.pending
    restored, _, _ = snap.load(False)
    assert restored["read_cold"]() == bytes(100000)


def test_index_failure_keeps_every_name_lazy_via_standard_pickle(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    values = {"cold": bytes(100000), "small": [1, 2], "module": os}
    snap.save(values)
    notices = []

    def broken_load(loader: Any) -> Never:
        loader.file.read(128)
        loader.file.close()
        raise AttributeError("changed pickle frame internals")

    namespace = state.LazyNamespace()
    with patch.object(state._IndexedUnpickler, "load", broken_load):
        report = state.load_state(snap.path, namespace, {}, log=notices.append)
    assert "error" not in report
    assert report["restored"] == sorted(values)
    assert report["lazy"] == sorted(values)
    assert isinstance(namespace.pending["cold"], bytes)
    assert len(notices) == 1
    assert "indexed restore" in notices[0]
    assert "changed pickle frame internals" in notices[0]
    for name, value in values.items():
        assert namespace[name] == value
    assert snap.save(namespace)["saved"] == sorted(values)


def test_stream_failure_saves_every_name_with_standard_pickle(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    values = {"cold": bytes(100000), "small": [1, 2], "module": os}
    snap.save(values)
    namespace, _, _ = snap.load()
    notices = []

    def broken_dump(writer: Any, snapshot: Any) -> Never:
        writer.framer.file_write(b"stale partial streamed file" * 8192)
        raise AttributeError("changed pickle writer internals")

    with (
        patch.object(state._StreamingPickler, "dump", broken_dump),
        patch.object(
            state,
            "loads_shared",
            side_effect=AssertionError("unpickled a cold value"),
        ),
    ):
        report = state.save_state(snap.path, namespace, {}, set(), log=notices.append)
    assert "error" not in report
    assert report["saved"] == sorted(values)
    assert len(notices) == 1
    assert "streamed save" in notices[0]
    assert "changed pickle writer internals" in notices[0]
    assert isinstance(namespace.pending["cold"], state._Slice)
    with Path(snap.path).open("rb") as file:
        _load_pickle(file)
        assert file.read() == b""
    # The old descriptor still works, and a new kernel reads the replacement.
    for name, value in values.items():
        assert namespace[name] == value
    restored, _, _ = snap.load()
    for name, value in values.items():
        assert restored[name] == value


def test_cpython_private_pickle_contract(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    assert state._IndexBase is pickle._Unpickler
    assert state._StreamBase is pickle._Pickler
    assert isinstance(getattr(state._IndexBase, "dispatch", None), dict)
    assert isinstance(getattr(state._StreamBase, "dispatch", None), dict)
    snap.save({"small": 3, "large": bytes(100000)})
    with Path(snap.path).open("rb") as file:
        reader = state._IndexedUnpickler(file)
        indexed = reader.load()
    assert isinstance(indexed, dict)
    for attr in ("metastack", "stack", "read", "append", "_unframer"):
        assert hasattr(reader, attr), attr
    assert hasattr(reader._unframer, "current_frame")
    assert callable(reader.load_empty_dictionary)
    assert isinstance(indexed["names"]["small"], state._Slice)
    assert isinstance(indexed["names"]["large"], state._Slice)
    frame = reader._unframer.current_frame
    if frame is not None:
        for attr in ("tell", "getbuffer", "seek"):
            assert callable(getattr(frame, attr)), attr
    output = io.BytesIO()
    writer = state._StreamingPickler(output)
    for attr in ("commit_frame", "file_write"):
        assert callable(getattr(writer.framer, attr)), attr
    assert callable(writer.memoize)
    writer.dump(indexed)
    standard = _unpickle(output.getvalue())
    assert standard == _read_snapshot(snap.path)


def test_a_user_reducer_can_read_a_still_pending_global(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": [1, 2, 3]})
    namespace, _, _ = snap.load()
    execute(
        namespace,
        "class Reader:\n"
        "    def __getstate__(self):\n"
        "        return {'size': len(cold)}\n"
        "reader = Reader()",
        prepare=False,
    )
    assert "cold" in namespace.pending
    report = snap.save(namespace)
    assert report["skipped"] == []
    assert "cold" not in namespace.pending
    restored, _, _ = snap.load()
    assert restored["reader"].size == 3


def test_a_failed_value_is_named_once_and_skipped_by_the_next_snapshot(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"broken": 4})
    saved = _read_snapshot(snap.path)
    saved["names"]["broken"] = b"invalid pickle"
    Path(snap.path).write_bytes(pickle.dumps(saved))
    namespace, _, _ = snap.load()
    with pytest.raises(state.RestoreError, match="broken.*UnpicklingError"):
        namespace["broken"]
    with pytest.raises(KeyError):
        namespace["broken"]
    report = snap.save(namespace)
    assert [item["name"] for item in report["skipped"]] == ["broken"]


def test_reflection_skips_a_stale_name_that_the_cell_itself_does_not_read(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save(
        {"warm": 1, "broken": types.ModuleType("gone_module"), "cold": bytes(1000)}
    )
    namespace, _, report = snap.load()
    assert report["lazy"] == ["broken", "cold", "warm"]
    listing = compile("globals()", "", "eval")
    with namespace.running_cell(listing, None):
        names = eval(listing, namespace)  # noqa: S307
        assert names.keys() & {"warm", "cold", "broken"} == {"warm", "cold"}
    assert namespace.last_used["cold"] == namespace.cell_number
    mixed, _, _ = snap.load()
    suffix = compile("broken", "", "eval")
    with (
        pytest.raises(state.RestoreError, match="broken"),
        mixed.running_cell(listing, suffix),
    ):
        pytest.fail("a direct read must fail before the cell runs")
    assert [item["name"] for item in snap.save(namespace)["skipped"]] == ["broken"]


def test_concurrent_first_read_decodes_one_object(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"value": [1, 2, 3]})
    namespace, _, _ = snap.load()
    assert namespace.lock is not None
    inner_lock = namespace.lock
    workers = 8
    barrier = threading.Barrier(workers)
    all_contending = threading.Event()
    entered_lock = threading.Lock()
    entered_count = 0
    active_loads = 0
    original = state.loads_shared

    class ContendedLock:
        def __enter__(self) -> None:
            nonlocal entered_count
            with entered_lock:
                entered_count += 1
                if entered_count >= workers:
                    all_contending.set()
            inner_lock.acquire()

        def __exit__(self, *exc: object) -> None:
            inner_lock.release()

    def slow_load(*args: Any) -> Any:
        nonlocal active_loads
        with entered_lock:
            active_loads += 1
            if active_loads > 1:
                all_contending.set()
        assert all_contending.wait(timeout=10)
        return original(*args)

    def read(_: int) -> Any:
        barrier.wait(timeout=10)
        return namespace["value"]

    with (
        patch.object(namespace, "lock", ContendedLock()),
        patch.object(state, "loads_shared", side_effect=slow_load) as loader,
        concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool,
    ):
        values = list(pool.map(read, range(workers)))
    assert loader.call_count == 1
    assert all(value is values[0] for value in values)


def test_namespace_views_include_cold_names_and_keys_stay_live(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": 1})
    namespace, _, _ = snap.load()
    keys = namespace.keys()
    assert "cold" in namespace
    assert "cold" in keys
    assert len(namespace) == 2  # cold and __name__
    assert "cold" in namespace.pending
    namespace["extra"] = 2
    assert "extra" in keys
    assert namespace.get("cold") == 1
    assert "cold" not in namespace.pending


def test_foreign_restore_is_eager_then_saves_a_current_lazy_snapshot(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"data": [1, 2], "module": os})
    saved = _read_snapshot(snap.path)
    saved["writer_python"] = "cpython-foreign"
    original = pickle.dumps(saved)
    Path(snap.path).write_bytes(original)
    namespace, _, report = snap.load()
    assert not namespace.pending
    assert "lazy" not in report
    assert namespace["module"] is os
    snap.save(namespace)
    assert _read_snapshot(snap.path)["writer_python"] == sys.implementation.cache_tag
    _, _, report = snap.load()
    assert report["lazy"] == ["data", "module"]
    (copy,) = Path(snap.path + ".originals").glob("*.state")
    assert copy.read_bytes() == original


def test_a_dotted_import_restores_the_base_of_a_class(tmp_path: Path) -> None:
    import http

    snap = Snapshot(tmp_path)
    snap.save(
        {"http": http},
        {
            "http": "import http.server",
            "Handler": "class Handler(http.server.BaseHTTPRequestHandler): pass",
        },
    )
    with patch.dict(sys.modules), patch.dict(vars(http)):
        sys.modules.pop("http.server", None)
        vars(http).pop("server", None)
        namespace, _, _ = snap.load()
        base = namespace["http"].server.BaseHTTPRequestHandler
        assert issubclass(namespace["Handler"], base)


def test_saved_modules_import_once_at_first_use(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"module": os}, {"module": "import os as module"})
    with patch.object(
        state.importlib, "import_module", wraps=state.importlib.import_module
    ) as importer:
        namespace, _, report = snap.load()
        assert report["lazy"] == ["module"]
        importer.assert_not_called()
        assert namespace["module"] is os
        assert namespace["module"] is os
        importer.assert_called_once_with("os")


def test_kernel_dynamic_reads_and_static_global_deletes_match_live_names(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    kernel = Kernel()
    try:
        done = kernel.execute(
            "cold = 4\na = 3\n"
            "def read():\n    return eval('cold')\n"
            "def erase():\n    global a\n    del a"
        )
        assert done["status"] == "ok"
        kernel.send({"type": "snapshot", "id": "snap", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "snap")["status"] == "ok"
    finally:
        kernel.close()
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "r", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "r")["status"] == "ok"
        result = kernel.execute(
            "import __main__\n"
            "from concurrent.futures import ThreadPoolExecutor\n"
            "with ThreadPoolExecutor(2) as pool:\n"
            "    print(list(pool.map(lambda _: read(), range(2))))\n"
            "print(__main__.cold)\n"
            "erase()\n"
            "print('a' in globals())"
        )
        assert result["status"] == "ok", result
        assert result["output"].strip() == "[4, 4]\n4\nFalse"
    finally:
        kernel.close()


def test_kernel_discards_only_named_cold_values_without_loading(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"scratch": 1, "keep": 2, "warm": 3, "changed": 4, "module": os})
    saved = _read_snapshot(snap.path)
    saved["names"]["scratch"] = bytes(1000)
    Path(snap.path).write_bytes(pickle.dumps(saved))
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "restore", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "restore")["status"] == "ok"
        result = kernel.execute(
            "assert cells.cold(limit=1) == {'scratch': 1000}\n"
            "assert warm == 3\n"
            "changed = 5\n"
            "assert cells.usage().variables == 2\n"
            "_drop = cells.discard_cold('scratch', 'warm', 'changed', 'module', 'x')\n"
            "assert _drop == {'scratch': 1000}\n"
            "assert list(cells.cold()) == ['keep']"
        )
        assert result["status"] == "ok", result
        kernel.send({"type": "snapshot", "id": "snap", "path": snap.path})
        snapshot = kernel.wait_for(lambda f: f.get("id") == "snap")
        assert snapshot["state"]["skipped"] == []
        restored, _, _ = snap.load()
        assert "scratch" not in restored
        assert restored["keep"] == 2 and restored["changed"] == 5
    finally:
        kernel.close()


def test_unchanged_kernel_snapshot_after_restore_writes_nothing(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": bytes(100000)})
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "restore", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "restore")["status"] == "ok"
        before = Path(snap.path).stat()
        kernel.send({"type": "snapshot", "id": "snap", "path": snap.path})
        snapshot = kernel.wait_for(lambda f: f.get("id") == "snap")
        assert snapshot["status"] == "ok"
        assert snapshot["state"]["saved"] == ["cold"]
        assert "restored" not in snapshot["state"]
        after = Path(snap.path).stat()
        assert (before.st_ino, before.st_mtime_ns, before.st_size) == (
            after.st_ino,
            after.st_mtime_ns,
            after.st_size,
        )
    finally:
        kernel.close()


def test_an_unread_snapshot_is_the_kernels_own_descriptor(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    # The daemon releases only a quiescent kernel, and a descriptor the
    # kernel does not name as its own counts as work it holds. A restored
    # kernel with one unread value was never released again.
    snap.save({"cold": bytes(100000), "warm": 1})
    held = (
        "import albedo_cells, albedo_quiescence, os\n"
        f"_snapshot = os.stat({snap.path!r})\n"
        "_held = {\n"
        "    fd for fd, device, inode, _ in albedo_quiescence.descriptors() or ()\n"
        "    if (device, inode) == (_snapshot.st_dev, _snapshot.st_ino)\n"
        "}\n"
        "print(bool(_held), _held <= albedo_cells.own_resources()[1])"
    )
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "restore", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "restore")["status"] == "ok"
        unread = kernel.execute("print(warm)\n" + held)
        assert unread["output"].split() == ["1", "True", "True"], unread
        # Once every value is read, nothing keeps the snapshot open.
        read = kernel.execute("print(len(cold))\n" + held)
        assert read["output"].split() == ["100000", "False", "True"], read
    finally:
        kernel.close()

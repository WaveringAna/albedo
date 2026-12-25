"""A restore reports which retained output it could not bring back.

The daemon says nothing to the model after a lossless restore and names what
was lost otherwise (robot-docs/kernel.md), so `output_lost` must be empty only
when every retained channel came back. E2E restores real kernels; this
removes a spill file between save and restore, which E2E cannot time.
A saved alias of the output binding must also read the live retained output.
"""

import contextlib
import pickle
import sys
import tempfile
from pathlib import Path
from typing import Any, Self

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
import albedo_api
import albedo_capture
import albedo_cells
import albedo_state


class Saved:
    """A kernel state saved with one retained cell output spilled to disk."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            self.directory = tempfile.TemporaryDirectory()
            self.stack.callback(self.directory.cleanup)
            previous = albedo_capture.STATE.spill_dir
            albedo_capture.STATE.spill_dir = self.directory.name
            self.stack.callback(setattr, albedo_capture.STATE, "spill_dir", previous)
            albedo_cells.ARCHIVES.clear()
            self.stack.callback(albedo_cells.ARCHIVES.clear)
            self.path = str(Path(self.directory.name) / "session.state")
            capture = albedo_capture.Capture("cell-1", "cell")
            capture.write("kept output\n")
            albedo_cells.remember(capture)
            albedo_state.save_state(
                self.path, {}, {}, set(), albedo_cells.save_kernel(self.path)
            )
            saved = capture.persist()
            assert saved is not None and isinstance(saved["spill"], str)
            self.spill: str = saved["spill"]
            albedo_cells.ARCHIVES.clear()
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def restore(self) -> dict[str, object]:
        return albedo_state.load_state(self.path, {}, {}, albedo_cells.restore_kernel)


def _read_pickle(path: Path) -> Any:
    return pickle.loads(path.read_bytes())  # noqa: S301


def test_snapshot_identifies_the_writer_and_legacy_snapshots_restore() -> None:
    with Saved() as fixture:
        path = Path(fixture.path)
        albedo_state.save_state(fixture.path, {"value": complex(3, 4)}, {}, set())
        saved = _read_pickle(path)
        assert saved.pop("writer_python") == sys.implementation.cache_tag
        path.write_bytes(pickle.dumps(saved))
        namespace = {}
        report = albedo_state.load_state(fixture.path, namespace, {})
        assert report["failed"] == []
        assert namespace["value"] == pytest.approx(complex(3, 4))


def test_custom_plugin_value_requires_a_matching_writer() -> None:
    with Saved() as fixture:
        # Plugin hooks can return objects directly in the outer pickle.
        path = Path(fixture.path)
        value = Path("plugin-state")
        albedo_state.save_state(fixture.path, {}, {}, set(), value)
        seen = []

        def restore_kernel(state: object) -> list[str]:
            seen.append(state)
            return []

        assert (
            albedo_state.load_state(fixture.path, {}, {}, restore_kernel)["failed"]
            == []
        )
        assert seen == [value]
        saved = _read_pickle(path)
        saved["writer_python"] = "cpython-foreign"
        path.write_bytes(pickle.dumps(saved))
        assert "error" in albedo_state.load_state(fixture.path, {}, {}, restore_kernel)
        assert seen == [value]


def test_checkpoint_waits_for_a_failed_original_copy() -> None:
    with Saved() as fixture:
        path = Path(fixture.path)
        saved = _read_pickle(path)
        del saved["writer_python"]
        original = pickle.dumps(saved)
        path.write_bytes(original)
        archive = path.with_suffix(".state.originals")
        archive.touch()
        assert "error" in fixture.restore()
        assert "error" in albedo_state.save_state(fixture.path, {}, {}, set())
        assert path.read_bytes() == original

        archive.unlink()
        assert "error" not in albedo_state.save_state(fixture.path, {}, {}, set())
        (copy,) = archive.glob("*.state")
        assert copy.read_bytes() == original
        assert _read_pickle(path)["writer_python"] == sys.implementation.cache_tag


def test_a_complete_restore_reports_nothing_lost() -> None:
    with Saved() as fixture:
        assert fixture.restore()["output_lost"] == []
        assert albedo_cells.retained("cell-1").read(0, 100) == "kept output\n"


def test_long_provider_ids_keep_output_across_repeated_restores() -> None:
    with Saved() as fixture:
        id = "cell/" + "🦊provider/state" * 300
        capture = albedo_capture.Capture(id, "cell")
        capture.write("long-id output\n")
        albedo_cells.remember(capture)
        for _ in range(2):
            kernel = albedo_cells.save_kernel(fixture.path)
            assert kernel["lost"] == []
            albedo_state.save_state(fixture.path, {}, {}, set(), kernel)
            albedo_cells.ARCHIVES.clear()
            assert fixture.restore()["output_lost"] == []
            revived = albedo_cells.retained(id)
            assert revived.read(0, 100) == "long-id output\n"
            assert revived.spill is not None
            assert len(Path(revived.spill).name.encode()) < 100


def test_native_output_survives_and_accepts_later_writes() -> None:
    with Saved() as fixture:
        previous = albedo_cells.STATE.native
        fixture.stack.callback(setattr, albedo_cells.STATE, "native", previous)
        capture = albedo_capture.Capture("native", "native")
        capture.write("before\n")
        albedo_cells.remember(capture)
        albedo_state.save_state(
            fixture.path, {}, {}, set(), albedo_cells.save_kernel(fixture.path)
        )
        albedo_cells.ARCHIVES.clear()
        assert fixture.restore()["output_lost"] == []
        albedo_cells.STATE.native.write("after\n")
        assert albedo_cells.retained("native").read() == "before\nafter\n"


def test_a_saved_output_alias_reads_output_retained_after_the_save() -> None:
    # A model may keep `read = output.read`; the restored alias must reach the
    # kernel's retained output, not a copy taken when the state was saved.
    with Saved() as fixture:
        alias: dict[str, object] = {"read": albedo_cells._build_output_binding().read}
        report = albedo_state.save_state(fixture.path, alias, {}, set())
        assert report["saved"] == ["read"]
        capture = albedo_capture.Capture("cell-2", "cell")
        capture.write("after the save\n")
        albedo_cells.remember(capture)
        namespace: dict[str, Any] = {}
        albedo_state.load_state(fixture.path, namespace, {})
        assert namespace["read"]("cell-2", 0, 100) == "after the save\n"


def test_a_vanished_spill_file_is_named() -> None:
    with Saved() as fixture:
        Path(fixture.spill).unlink()
        assert fixture.restore()["output_lost"] == ["cell-1"]


def test_a_partial_plugin_save_keeps_the_rest_and_names_the_loss() -> None:
    with Saved() as fixture:
        restored: list[object] = []

        def save(path: str) -> object:
            raise albedo_api.PartialSave(["job a"], ["job b"])

        albedo_cells.STATE_HOOKS["book"] = (
            save,
            lambda state, _: restored.append(state),
        )
        fixture.stack.callback(albedo_cells.STATE_HOOKS.pop, "book")
        albedo_state.save_state(
            fixture.path, {}, {}, set(), albedo_cells.save_kernel(fixture.path)
        )
        assert fixture.restore()["output_lost"] == ["book: job b"]
        assert restored == [["job a"]]

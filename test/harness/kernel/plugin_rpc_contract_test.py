"""Kernel plugin RPC values and failures at the Python binding boundary."""

import asyncio
import os
import select
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Never, cast
from unittest.mock import AsyncMock, patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_helper_lifetime
import albedo_spare
import hypothesis_profiles
import subproc
from albedo_api import HostError, PythonApi, Record
from albedo_plugins import (
    artifacts,
    cua,
    files,
    mail,
    paperclips,
    remote,
    webhooks,
    work,
)


def api(host: Any) -> PythonApi:
    return cast("PythonApi", SimpleNamespace(host=host))


def test_work_session_assignments() -> None:
    host = AsyncMock(return_value={})
    agent = SimpleNamespace(id="second")
    with patch.object(work._STATE, "host", None):
        ledger = cast("work.Work", work.setup(api(host))["work"])
        with pytest.raises(TypeError):
            asyncio.run(ledger.update(1, revision=2, sessions=[agent, None]))
        host.assert_not_awaited()
        for value, ids in [
            ("first", ["first"]),
            (agent, ["second"]),
            (["first", agent], ["first", "second"]),
            ([], []),
        ]:
            asyncio.run(ledger.update(1, revision=2, sessions=value))
            host.assert_awaited_with(
                "work.update", {"id": 1, "revision": 2, "sessions": ids}
            )
        asyncio.run(ledger.update(1, revision=2, status="done"))
        host.assert_awaited_with(
            "work.update", {"id": 1, "revision": 2, "status": "done"}
        )


@given(message=st.text())
@settings(max_examples=hypothesis_profiles.cases(30))
def test_host_failures_keep_their_code_and_plugin_type(message: str) -> None:
    async def host(method: str, args: dict[str, Any]) -> Never:
        raise HostError("unavailable", message)

    with (
        patch.object(webhooks._STATE, "host", None),
        patch.object(mail._STATE, "host", None),
    ):
        hooks = cast("webhooks.Webhooks", webhooks.setup(api(host))["webhooks"])
        mail.setup(api(host))
        with pytest.raises(webhooks.WebhookError) as caught:
            asyncio.run(hooks.list())
    assert not isinstance(caught.value, mail.MailError)
    assert caught.value.code == "unavailable"
    assert str(caught.value) == message


@given(hook_id=st.integers(min_value=1), vent_id=st.integers(min_value=1))
@settings(max_examples=hypothesis_profiles.cases(20))
def test_webhook_keys_and_paperclip_namespace(hook_id: int, vent_id: int) -> None:
    data = {
        "intake_url": f"http://localhost/hooks/{hook_id}",
        "signature_header": "X-Sig",
        "signature_prefix": "sha256=",
    }
    vent = {"id": vent_id}
    host = AsyncMock(side_effect=[[data], vent, [vent], vent])
    with (
        patch.object(webhooks._STATE, "host", None),
        patch.object(paperclips._STATE, "host", None),
    ):
        hooks = cast("webhooks.Webhooks", webhooks.setup(api(host))["webhooks"])
        exports = paperclips.setup(api(host))
        clips = cast("paperclips.Paperclips", exports["paperclips"])
        hook = asyncio.run(hooks.list())[0]
        assert dict(hook) == data
        assert isinstance(asyncio.run(clips.vent("bug", "details")), Record)
        assert isinstance(asyncio.run(clips.list())[0], Record)
        assert asyncio.run(clips.resolve(vent_id, "fixed")).id == vent_id
    assert [call.args[0] for call in host.await_args_list] == [
        "webhooks.list",
        "paperclips.vent",
        "paperclips.list",
        "paperclips.resolve",
    ]


def test_artifact_url_uses_daemon_origin() -> None:
    host = AsyncMock(side_effect=[{"path": "/frame"}, "http://localhost:8765/"])
    with patch.object(artifacts._STATE, "host", None):
        binding = cast("artifacts.Artifacts", artifacts.setup(api(host))["artifacts"])
        assert asyncio.run(binding.url("id")) == "http://localhost:8765/frame"
    assert host.await_args_list[-1].args == ("artifacts.web_origin", {})


def test_find_reports_status_two_even_with_clipped_output() -> None:
    with (
        patch.object(files.shutil, "which", return_value="/bin/rg"),
        patch.object(
            files, "_run", AsyncMock(return_value=(2, "partial output", True))
        ),
        pytest.raises(files.FilesError, match="exit status 2"),
    ):

        async def find() -> Any:
            return await files.Files().find("needle")

        asyncio.run(find())


@pytest.mark.parametrize(
    ("plugin", "value"),
    [(cua, {"socket": "/tmp/driver.sock"}), (remote, {"host": "remote.example"})],
    ids=["cua", "remote"],
)
def test_cua_and_remote_use_only_host_settings(
    plugin: Any, value: dict[str, str]
) -> None:
    def host(method: str, args: dict[str, Any]) -> dict[str, str]:
        assert method == f"{plugin.__name__.split('.')[-1]}.settings"
        assert args == {}
        return value

    with (
        (
            patch.object(
                remote._STATE, "api", SimpleNamespace(host_now=host), create=True
            )
            if plugin is remote
            else patch.object(plugin._STATE, "settings_call", host)
        ),
        patch(
            "builtins.open",
            side_effect=AssertionError("kernel opened a settings file"),
        ),
    ):
        assert plugin._settings() == value


def test_edit_refuses_an_oversized_file() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "large"
        with path.open("wb") as stream:
            stream.truncate(files._MAX_EDIT_BYTES + 1)
        with (
            patch.object(
                Path, "open", side_effect=AssertionError("opened oversized file")
            ),
            pytest.raises(ValueError, match="file exceeds"),
        ):
            files.Files().edit(path, "old", "new")
        assert path.stat().st_size == files._MAX_EDIT_BYTES + 1


def test_spare_imports_the_relocated_hook_module() -> None:
    modules = albedo_spare.preload(['["hook"]'])
    assert modules == ["albedo_hook"]
    assert albedo_spare.preimport(modules)


def test_driver_control_eof_reaps_the_process_group() -> None:
    reading, writing = os.pipe()
    with subproc.popen(
        [
            sys.executable,
            albedo_helper_lifetime.__file__,
            str(reading),
            sys.executable,
            "-c",
            "import os, time; print(os.getpid(), flush=True); time.sleep(60)",
        ],
        pass_fds=(reading,),
        stdout=subprocess.PIPE,
        text=True,
    ) as guard:
        os.close(reading)
        try:
            assert guard.stdout is not None
            assert select.select([guard.stdout], [], [], 10)[0]
            pid = int(guard.stdout.readline())
        finally:
            os.close(writing)
        guard.wait(timeout=10)
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)

"""Colab protocol tests: local refusals and interrupted downloads need no live GPU.

The daemon cannot deterministically reproduce an occupied Colab ssh slot or a
proxy that ignores Range; these tests exercise those responses locally.
"""

import asyncio
import contextlib
import json
import os
import socket
import sys
import tempfile
import threading
import urllib.parse
from collections.abc import Generator
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Never, Self, override
from unittest.mock import AsyncMock, patch

import pytest

import albedo_ssh
import scratch
import subproc
from albedo_api import HostError
from albedo_capture import Capture
from albedo_plugins import colab
from fixtures.python_api import plugin_api

ROOT = Path(__file__).resolve().parents[3]

scratch.claim("harness")

REAL_ACCOUNT = colab._account
ACCOUNT = {"access": "test-token", "email": "user@example.com"}


def instance(**fields: Any) -> colab.ColabInstance:
    return colab.ColabInstance(
        {
            "id": "gpu-t4-1",
            "endpoint": "gpu-t4-1",
            "name": "dev-t4",
            "variant": "GPU",
            "accelerator": "T4",
            "shape": "standard",
            "status": "active",
            "url": None,
            "token": None,
            "token_expires_in": None,
            "raw": {},
            **fields,
        }
    )


@contextmanager
def runtime_proxy(
    status: int, body: bytes, headers: dict[str, str] | None = None
) -> Generator[tuple[str, list[tuple[str, Any]]]]:
    requests = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            requests.append((self.path, self.headers))
            self.send_response(status)
            for key, value in (headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(body)

        @override
        def log_message(self, format: str, *args: Any) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True
    )
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_port}", requests
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


class Colab(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            self.home = tempfile.mkdtemp(prefix="albedo-colab-home-")
            (Path(self.home) / ".ssh").mkdir()
            env = patch.dict(os.environ, {"HOME": self.home})
            env.start()
            self.callback(env.stop)
            account = patch.object(colab, "_account", AsyncMock(return_value=ACCOUNT))
            account.start()
            self.callback(account.stop)
            route = patch.object(colab, "_route", AsyncMock(return_value=None))
            route.start()
            self.callback(route.stop)
            self.callback(albedo_ssh.ALIASES.clear)
        except BaseException:
            self.close()
            raise
        return self


def test_account_comes_from_the_daemon_and_its_refusal_is_a_colab_error() -> None:
    with Colab():

        async def run() -> None:
            class Refused(Exception):
                pass

            calls = []

            async def host(method: str, args: Any) -> Never:
                calls.append(method)
                raise Refused("Google Colab is not authenticated; run /login")

            with (
                patch.object(colab, "_account", REAL_ACCOUNT),
                patch.multiple(colab, host_call=host, HostErrorType=Refused),
                pytest.raises(colab.ColabError) as cm,
            ):
                await colab._account()
            assert calls == ["colab.account"]
            assert "not authenticated" in str(cm.value)

        asyncio.run(run())


def test_instances_query() -> None:
    with Colab():

        async def run() -> None:
            body = (
                b")]}'\n"
                + json.dumps(
                    {
                        "assignments": [
                            {
                                "endpoint": "gpu-t4-s-12345",
                                "name": "colab-t4",
                                "variant": "GPU",
                                "accelerator": "T4",
                                "shape": "standard",
                                "status": "active",
                                "runtimeProxyInfo": {
                                    "url": "https://vm1.colab.googleusercontent.com",
                                    "token": "proxy-tok-123",
                                    "tokenExpiresInSeconds": 3600,
                                },
                            }
                        ]
                    }
                ).encode()
            )
            with patch.object(colab, "_send", return_value=(200, body)) as send:
                found = await colab.instances()
            assert len(found) == 1
            inst = found[0]
            assert inst.id == "gpu-t4-s-12345"
            assert inst.gpu == "T4"
            assert inst.url == "https://vm1.colab.googleusercontent.com"
            assert inst.token == "proxy-tok-123"
            method, url, headers, _, _ = send.call_args[0]
            assert method == "GET"
            assert "/tun/m/assignments?authuser=0" in url
            assert headers["Authorization"] == "Bearer test-token"
            assert headers["X-Colab-Tunnel"] == "Google"

        asyncio.run(run())


def test_status_summary_and_single_lookup() -> None:
    with Colab():

        async def run() -> None:
            with patch.object(colab, "instances", AsyncMock(return_value=[instance()])):
                overall = await colab.status()
                assert overall.authenticated
                assert overall.email == "user@example.com"
                assert overall.active == 1
                assert "gpu-t4-1" in str(overall)
                assert (await colab.status("gpu-t4-1")).id == "gpu-t4-1"
                assert (await colab.status("dev-t4")).id == "gpu-t4-1"
                with pytest.raises(colab.ColabError):
                    await colab.status("missing-instance")

        asyncio.run(run())


def test_launch_provisions_with_the_xsrf_token() -> None:
    with Colab():

        async def run() -> None:
            xsrf = b')]}\'\n{"token": "xsrf-token-123"}'
            assigned = json.dumps(
                {
                    "assignment": {
                        "endpoint": "gpu-t4-assigned-999",
                        "variant": "GPU",
                        "accelerator": "T4",
                        "shape": "highmem",
                        "runtimeProxyInfo": {"url": "https://vm", "token": "tok-t4"},
                    }
                }
            ).encode()
            with patch.object(
                colab, "_send", side_effect=[(200, xsrf), (200, assigned)]
            ) as send:
                inst = await colab.launch(gpu="T4", mem="high")
            assert inst.id == "gpu-t4-assigned-999"
            assert inst.mem == "high"
            (m1, u1, _, b1, _), (m2, u2, h2, b2, _) = (
                c[0] for c in send.call_args_list
            )
            assert m1 == "GET"
            for part in (
                "/tun/m/assign",
                "authuser=0",
                "variant=GPU",
                "accelerator=T4",
                "shape=hm",
            ):
                assert part in u1
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(u1).query)
            assert len(query.get("nbh", [])) == 1
            nbh = query["nbh"][0]
            assert len(nbh) == 44
            assert "-" not in nbh
            assert nbh.endswith(".")
            assert b1 is None
            assert m2 == "POST"
            assert "/tun/m/assign" in u2
            assert h2["X-Goog-Colab-Token"] == "xsrf-token-123"
            assert b2 is None

        asyncio.run(run())


def test_launch_returns_an_existing_assignment() -> None:
    with Colab():

        async def run() -> None:
            existing = json.dumps(
                {
                    "endpoint": "gpu-t4-existing-111",
                    "variant": "GPU",
                    "accelerator": "T4",
                    "runtimeProxyInfo": {"url": "https://vm", "token": "tok"},
                }
            ).encode()
            with patch.object(colab, "_send", return_value=(200, existing)) as send:
                inst = await colab.launch(gpu="T4")
            assert inst.id == "gpu-t4-existing-111"
            assert send.call_count == 1

        asyncio.run(run())


def test_launch_capacity_exhausted() -> None:
    with Colab():

        async def run() -> None:
            with (
                patch.object(colab, "_send", return_value=(503, b"Resource exhausted")),
                pytest.raises(colab.ColabError) as cm,
            ):
                await colab.launch(gpu="A100")
            assert "capacity exhausted" in str(cm.value)
            assert cm.value.status == 503

        asyncio.run(run())


def test_stop_instance_and_already_stopped() -> None:
    with Colab():

        async def run() -> None:
            xsrf = b')]}\'\n{"token": "unassign-xsrf-456"}'
            with patch.object(
                colab, "_send", side_effect=[(200, xsrf), (204, b"")]
            ) as send:
                result = await colab.stop("gpu-t4-s-12345")
            assert result.success
            (m1, u1, _, _, _), (m2, u2, h2, _, _) = (c[0] for c in send.call_args_list)
            assert (m1, m2) == ("GET", "POST")
            for url in (u1, u2):
                assert "/tun/m/unassign/gpu-t4-s-12345" in url
            assert h2["X-Goog-Colab-Token"] == "unassign-xsrf-456"

            with patch.object(colab, "_send", return_value=(404, b"Not Found")):
                result = await colab.stop("already-stopped")
            assert not result.success
            assert "not found or already stopped" in str(result.message)

        asyncio.run(run())


def test_connect_names_the_host_in_memory_and_leaves_ssh_config_alone() -> None:
    with Colab() as env:

        async def run() -> None:
            ssh = Path(env.home) / ".ssh"
            (ssh / "id_ed25519.pub").write_text("ssh-ed25519 AAAA test@box\n")
            live = instance(
                url="https://vm.colab.googleusercontent.com", token="proxy tok/1"
            )
            reached = AsyncMock(return_value="connection")
            with (
                patch.object(colab, "instances", AsyncMock(return_value=[live])),
                patch.object(colab.remote, "connect", reached),
            ):
                result = await live.connect(remote_cwd="/content/project")

            assert result == "connection"
            reached.assert_awaited_once_with(
                "colab-gpu-t4-1",
                remote_cwd="/content/project",
                python="/usr/bin/python3",
                modules=None,
                timeout=60.0,
            )
            assert list(ssh.iterdir()) == [ssh / "id_ed25519.pub"]

            argv = albedo_ssh.base("colab-gpu-t4-1")
            options = [argv[i + 1] for i, arg in enumerate(argv) if arg == "-o"]
            assert options[0].startswith("ProxyCommand=")
            assert options[0].endswith("/runtime/services/albedo_ws.py")
            assert options.index("StrictHostKeyChecking=no") < options.index(
                "StrictHostKeyChecking=accept-new"
            )
            assert "User=root" in options

            environment = albedo_ssh.env("colab-gpu-t4-1")
            assert (
                environment["ALBEDO_WS_URL"]
                == "wss://vm.colab.googleusercontent.com/colab/ssh?colab-runtime-proxy-token=proxy+tok%2F1"
            )
            assert json.loads(environment["ALBEDO_WS_HEADERS"]) == {
                "X-Colab-Ssh-Pubkey": "ssh-ed25519 AAAA test@box"
            }
            assert "wss://" not in " ".join(argv)
            assert "proxy+tok" not in " ".join(argv)
            assert "ALBEDO_WS_URL" not in albedo_ssh.env("other-host")

            with patch.object(colab, "_send", return_value=(404, b"")):
                await colab.stop(live)
            assert "colab-gpu-t4-1" not in albedo_ssh.ALIASES

        asyncio.run(run())


def test_connect_needs_a_runtime_proxy_and_a_public_key() -> None:
    with Colab():

        async def run() -> None:
            waiting = instance()
            with (
                patch.object(colab, "instances", AsyncMock(return_value=[waiting])),
                pytest.raises(colab.ColabError),
            ):
                await colab.connect("gpu-t4-1")

            ready = instance(url="https://vm", token="t")
            with (
                patch.object(colab, "instances", AsyncMock(return_value=[ready])),
                pytest.raises(colab.ColabError),
            ):
                await colab.connect("gpu-t4-1")
            assert albedo_ssh.ALIASES == {}

        asyncio.run(run())


def test_importing_the_plugin_does_not_import_pydantic() -> None:
    # Loading the plugin at kernel startup must not pay for Pydantic;
    # its models build lazily on the first assignment parse.
    with Colab():
        code = (
            "import sys\n"
            f"sys.path.insert(0, {str(ROOT / 'python')!r})\n"
            "import albedo_api\n"
            "from albedo_plugins import colab\n"
            "assert 'pydantic' not in sys.modules, 'colab import loaded pydantic'\n"
            "colab._parse_instance({'endpoint': 'e1'})\n"
            "assert 'pydantic' in sys.modules, "
            "'assignment parse should build its models'\n"
        )
        result = subproc.run(
            [sys.executable, "-c", code],
            capture_output=True,
            text=True,
            check=False,
        )
        assert result.returncode == 0, result.stderr


def test_parse_instance_preserves_aliases_defaults_and_raw() -> None:
    with Colab():
        full = colab._parse_instance(
            {
                "endpoint": "gpu-1",
                "name": "dev",
                "variant": "TPU",
                "accelerator": "v5e1",
                "shape": "highmem",
                "status": "active",
                "runtimeProxyInfo": {
                    "url": "https://vm",
                    "token": "proxy-tok",
                    "tokenExpiresInSeconds": 3600,
                },
                "unknownServerField": {"kept": True},
            }
        )
        assert isinstance(full, colab.ColabInstance)
        assert (full.id, full.endpoint) == ("gpu-1", "gpu-1")
        assert full.tpu == "v5e1"
        assert full.mem == "high"
        assert full.token == "proxy-tok"
        assert full.token_expires_in == 3600
        assert full.raw["unknownServerField"] == {"kept": True}

        minimal = colab._parse_instance({"id": "only-id"})
        assert minimal.id == "only-id"
        assert minimal.variant == "GPU"
        assert minimal.shape == "standard"
        assert minimal.status == "active"
        assert minimal.name is None
        assert minimal.url is None
        assert minimal.token is None
        assert (
            colab._parse_instance({"endpoint": "", "id": "fallback"}).id == "fallback"
        )


def test_malformed_assignment_is_field_specific_and_never_leaks_token() -> None:
    with Colab():
        secret = "proxy-secret-never-in-error"
        cases = (
            ({"endpoint": 123}, "endpoint"),
            ({"name": "no-id"}, "endpoint"),
            ({"endpoint": "e", "variant": 42}, "variant"),
            ({"endpoint": "e", "accelerator": ["T4"]}, "accelerator"),
            (
                {
                    "endpoint": "e",
                    "runtimeProxyInfo": {
                        "token": secret,
                        "tokenExpiresInSeconds": "not-a-number",
                    },
                },
                "runtimeProxyInfo.tokenExpiresInSeconds",
            ),
            (
                {"endpoint": "e", "runtimeProxyInfo": ["not-an-object"]},
                "runtimeProxyInfo",
            ),
            (
                {
                    "endpoint": "e",
                    "runtimeProxyInfo": {"token": {"value": secret}},
                },
                "runtimeProxyInfo.token",
            ),
        )
        for payload, field in cases:
            with pytest.raises(colab.ColabError) as cm:
                colab._parse_instance(payload)
            assert field in str(cm.value)
            assert secret not in str(cm.value)


def test_instances_reject_malformed_payloads() -> None:
    with Colab():

        async def run() -> None:
            bodies = (
                ({"assignments": "not-a-list"}, "assignments"),
                ({"noAssignments": []}, "assignments"),
                (
                    {"assignments": [{"endpoint": "e", "shape": 99}]},
                    "assignments[0].shape",
                ),
                ({"assignments": [42]}, "assignments[0]"),
                ({"assignments": [{"name": "no-id"}]}, "assignments[0].endpoint"),
                ([{"endpoint": "e", "status": {}}], "assignments[0].status"),
                ("not-an-object", "assignments"),
            )
            for payload, field in bodies:
                body = b")]}'\n" + json.dumps(payload).encode()
                with (
                    patch.object(colab, "_send", return_value=(200, body)),
                    pytest.raises(colab.ColabError) as cm,
                ):
                    await colab.instances()
                assert field in str(cm.value)
                assert "test-token" not in str(cm.value)

            bare = b")]}'\n" + json.dumps([{"id": "bare-1"}]).encode()
            with patch.object(colab, "_send", return_value=(200, bare)):
                found = await colab.instances()
            assert [inst.id for inst in found] == ["bare-1"]
            assert found[0].variant == "GPU"

        asyncio.run(run())


def test_launch_rejects_malformed_assignment_without_leaking_token() -> None:
    with Colab():

        async def run() -> None:
            secret = "launch-secret-never-in-error"
            assigned = json.dumps(
                {
                    "assignment": {
                        "endpoint": "gpu-1",
                        "runtimeProxyInfo": {
                            "token": secret,
                            "tokenExpiresInSeconds": {},
                        },
                    }
                }
            ).encode()
            with (
                patch.object(colab, "_send", return_value=(200, assigned)),
                pytest.raises(colab.ColabError) as cm,
            ):
                await colab.launch(gpu="T4")
            assert "runtimeProxyInfo.tokenExpiresInSeconds" in str(cm.value)
            assert secret not in str(cm.value)

        asyncio.run(run())


def test_setup_exports() -> None:
    with Colab():
        loop = asyncio.new_event_loop()
        api = plugin_api(
            loop,
            lambda m, a: asyncio.sleep(0),
            HostError,
            Capture,
            64 * 1024,
            lambda e: None,
            lambda c: None,
            lambda cls: None,
        )
        with patch.multiple(
            colab, host_call=colab.host_call, HostErrorType=colab.HostErrorType
        ):
            exports = colab.setup(api)
            assert colab.HostErrorType is HostError
        loop.close()
        assert sorted(exports) == [
            "ColabError",
            "ColabInstance",
            "ColabSshSessionError",
            "ColabStatus",
            "colab",
        ]
        assert exports["colab"] is colab.colab


def test_failed_connect_classifies_only_the_specific_refusal() -> None:
    with Colab() as env:

        async def run() -> None:
            (Path(env.home) / ".ssh" / "id_ed25519.pub").write_text(
                "ssh-ed25519 AAAA test"
            )
            for status, body, occupied in (
                (429, b'{"error":"already-active-session"}', True),
                (429, b'{"error":"rate-limit"}', False),
                (502, b"already-active-session", False),
                (101, b"", False),
            ):
                with runtime_proxy(status, body) as (url, requests):
                    live = instance(url=url, token="secret/never-log")
                    original = colab.RemoteError("original failure")
                    with (
                        patch.object(
                            colab, "instances", AsyncMock(return_value=[live])
                        ),
                        patch.object(
                            colab.remote, "connect", AsyncMock(side_effect=original)
                        ),
                        pytest.raises(
                            colab.ColabSshSessionError
                            if occupied
                            else colab.RemoteError
                        ) as caught,
                    ):
                        await colab.connect(live)
                    if occupied:
                        assert isinstance(caught.value, colab.ColabSshSessionError)
                        assert caught.value.status == 429
                        assert live.token is not None
                        assert live.token not in str(caught.value)
                        assert "destroys the VM" in str(caught.value)
                    else:
                        assert caught.value is original
                    path, headers = requests[0]
                    assert "/colab/ssh?" in path
                    assert headers["Upgrade"] == "websocket"
                    assert headers["X-Colab-Ssh-Pubkey"] == "ssh-ed25519 AAAA test"
                    assert headers["Sec-WebSocket-Version"] == "13"

        asyncio.run(run())


def test_probe_network_failure_preserves_original_error() -> None:
    with Colab() as env:

        async def run() -> None:
            (Path(env.home) / ".ssh" / "id_ed25519.pub").write_text(
                "ssh-ed25519 AAAA test"
            )
            with socket.socket() as closed:
                closed.bind(("127.0.0.1", 0))
                url = f"http://127.0.0.1:{closed.getsockname()[1]}"
            live = instance(url=url, token="secret")
            original = colab.RemoteError("original")
            with (
                patch.object(colab, "instances", AsyncMock(return_value=[live])),
                patch.object(colab.remote, "connect", AsyncMock(side_effect=original)),
                pytest.raises(colab.RemoteError) as caught,
            ):
                await colab.connect(live)
            assert caught.value is original

        asyncio.run(run())


def test_success_does_not_probe() -> None:
    with Colab() as env:

        async def run() -> None:
            (Path(env.home) / ".ssh" / "id_ed25519.pub").write_text(
                "ssh-ed25519 AAAA test"
            )
            with runtime_proxy(101, b"") as (url, requests):
                live = instance(url=url, token="secret")
                with (
                    patch.object(colab, "instances", AsyncMock(return_value=[live])),
                    patch.object(
                        colab.remote, "connect", AsyncMock(return_value="connection")
                    ),
                ):
                    assert (await colab.connect(live)) == "connection"
            assert requests == []

        asyncio.run(run())


def test_runtime_helpers_refresh_and_quote_paths_without_ssh() -> None:
    with Colab():

        async def run() -> None:
            response = {"type": "file", "content": "hello"}
            for name, path, route in (
                ("status", "", "/api/status"),
                ("contents", "a ?#%/b", "/api/contents/a%20%3F%23%25/b"),
                ("read", "text", "/api/contents/text"),
            ):
                with runtime_proxy(200, json.dumps(response).encode()) as (
                    url,
                    requests,
                ):
                    live = instance(url=url, token="secret")
                    with (
                        patch.object(
                            colab, "instances", AsyncMock(return_value=[live])
                        ) as listing,
                        patch.object(colab.remote, "connect", AsyncMock()) as ssh,
                    ):
                        if name == "status":
                            result = await colab.runtime_status(live)
                        elif name == "contents":
                            result = await colab.contents(live, path)
                        else:
                            result = await colab.read(live, path)
                    assert result == ("hello" if name == "read" else response)
                    listing.assert_awaited_once()
                    ssh.assert_not_called()
                    assert urllib.parse.urlsplit(requests[0][0]).path == route

        asyncio.run(run())


def test_pull_resume_and_ignored_range() -> None:
    with Colab() as env:

        async def run() -> None:
            for status, body, headers in (
                (206, b"def", {"Content-Range": "bytes 3-5/6"}),
                (200, b"abcdef", {"Content-Length": "6"}),
            ):
                with runtime_proxy(status, body, headers) as (url, requests):
                    live = instance(url=url, token="secret")
                    local = Path(env.home) / "download"
                    local.write_bytes(b"abc")
                    with patch.object(
                        colab, "instances", AsyncMock(return_value=[live])
                    ):
                        result = await colab.pull(live, "remote ?#", local)
                    assert result == local
                    assert local.read_bytes() == b"abcdef"
                    assert requests[0][1]["Range"] == "bytes=3-"
                    assert "/files/remote%20%3F%23?" in requests[0][0]

        asyncio.run(run())


def test_pull_rejects_bad_ranges_and_http_errors_without_overwriting() -> None:
    with Colab() as env:

        async def run() -> None:
            for status, headers in (
                (206, {"Content-Range": "bytes 0-2/3"}),
                (206, {"Content-Range": "garbage"}),
                (416, {}),
                (403, {}),
            ):
                with runtime_proxy(status, b"xyz", headers) as (url, _):
                    local = Path(env.home) / "download"
                    local.write_bytes(b"abc")
                    with pytest.raises(colab.ColabError) as caught:
                        await asyncio.to_thread(
                            colab._pull,
                            url + "?token=secret",
                            local,
                            resume=True,
                            route=None,
                        )
                    assert local.read_bytes() == b"abc"
                    assert "secret" not in str(caught.value)

        asyncio.run(run())


def test_pull_detects_truncation_and_keeps_partial_file() -> None:
    with Colab() as env:

        async def run() -> None:
            with runtime_proxy(206, b"d", {"Content-Range": "bytes 3-5/6"}) as (url, _):
                local = Path(env.home) / "download"
                local.write_bytes(b"abc")
                with pytest.raises(colab.ColabError, match="incomplete"):
                    await asyncio.to_thread(
                        colab._pull, url, local, resume=True, route=None
                    )
                assert local.read_bytes() == b"abcd"

        asyncio.run(run())


def test_pull_fresh_multichunk_file_replaces_local_when_resume_disabled() -> None:
    with Colab() as env:

        async def run() -> None:
            body = b"x" * ((2 << 20) + 17)
            with runtime_proxy(200, body, {"Content-Length": str(len(body))}) as (
                url,
                requests,
            ):
                local = Path(env.home) / "nested" / "download"
                local.parent.mkdir()
                local.write_bytes(b"old")
                await asyncio.to_thread(
                    colab._pull, url, local, resume=False, route=None
                )
                assert local.read_bytes() == body
                assert "Range" not in requests[0][1]

        asyncio.run(run())

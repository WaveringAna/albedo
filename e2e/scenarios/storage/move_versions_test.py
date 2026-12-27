"""Moving sessions between this checkout's daemon and an older one.

The older daemon is the reference build that test/reference-daemon.sh pins,
built once outside the checkout and cached. Both daemons are peers of the
running test, each with its own home, and the reference boots with its own
CLI. A move here is the real one: the source's driver reaches the target over
a loopback ssh, as in move_test, stages its bundle there and pumps segments
through its own relay into the target daemon. Host `current` runs commands
against this checkout's daemon and host `reference` against the older one.

A move from an older daemon to a newer one is supported, and must carry the
session whole (see robot-docs/workspaces.md, "Moves between versions"). A
move to an older daemon across a schema change is refused; the target's
column check is tested in process by
apps/albedo/test/albedo/records/transfer/move_preflight_test.gleam and
transfer_check_test.gleam.
"""

import hashlib
import hmac
import json
import os
import shlex
import shutil
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path
from types import TracebackType
from typing import Any, Self

import pytest

from harness import (
    OFFLINE,
    ROOT,
    Daemon,
    Provider,
    Reply,
    fresh_prompt,
    operation_id,
    python,
    text,
)
from scenario_support._transfer_support import (
    executable,
    idle,
    login_shell,
    preflight,
    read_move,
    remote_bin,
    settled_move,
    start_move,
    wait_for,
)
from scenario_support.reference_support import run_reference

FAKE_SSH = """#!/bin/sh
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
target=$1
shift
[ -n "$query" ] && exit 0
mkdir -p {root}/remote-"$target"
exec env -i HOME={root}/remote-"$target" ALBEDO_HOME="$(cat {hosts}/"$target")" \
PATH={path} SHELL={login} /bin/sh -c "$*"
"""

PROFILE = "versions"
NOTE = "the cache key is the prefix hash"
WORK = "ship the picker"
VENT = "the relay stalled"
SCHEDULED = "summarise the deploys"
HOOK = "deploys"
DELIVERY = b'{"status":"deployed"}'


def body(
    daemon: Daemon,
    path: str,
    payload: Any = None,
    *,
    method: str | None = None,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    with daemon.api(path, payload, method=method, headers=headers) as response:
        return json.load(response)


class Versions:
    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            self.cells: dict[str, str] = {}

            def reply(request: dict[str, Any]) -> Reply:
                prompt = fresh_prompt(request)
                for marker, source in self.cells.items():
                    if marker in prompt:
                        return python(source)
                return text("done")

            self.provider = self.stack.enter_context(Provider(reply))
            self.root = Path(tempfile.mkdtemp(prefix="versions-"))
            self.stack.callback(shutil.rmtree, self.root, True)
            self.hosts = self.root / "hosts"
            self.hosts.mkdir()

            def prepare(daemon: Daemon) -> None:
                config = {
                    "providers": {
                        PROFILE: {
                            "extension": "openai",
                            "baseUrl": self.provider.url,
                            "apiKey": "fixture-key",
                            "model": "fixture-model",
                            "protocol": "responses",
                        }
                    },
                    "active": PROFILE,
                }
                (daemon.home / "config.json").write_text(json.dumps(config))
                (daemon.home / "extensions.json").write_text(
                    json.dumps({**OFFLINE, "enabled": {"webhooks": True}})
                )
                daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
                daemon.env["PATH"] = self.ssh_path(daemon.env["PATH"])

            def prepare_reference(daemon: Daemon) -> None:
                prepare(daemon)
                run_reference(daemon)

            self.current = self.daemon("versions-current", prepare)
            self.reference = self.daemon("versions-reference", prepare_reference)
            (self.hosts / "current").write_text(str(self.current.home))
            (self.hosts / "reference").write_text(str(self.reference.home))
            # Two builds, not one daemon twice.
            assert (
                body(self.current, "/server")["digest"]
                != body(self.reference, "/server")["digest"]
            )
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def daemon(self, name: str, prepare: Callable[[Daemon], Any]) -> Daemon:
        """Boot a daemon this fixture discards when its block ends, failed
        or not: offline, without a standby, prepared by `prepare`."""
        daemon = Daemon(name)
        daemon.env["ALBEDO_STANDBY"] = "0"
        daemon.boot_action = prepare
        self.stack.callback(daemon.discard)
        daemon.boot()
        return daemon

    def ssh_path(self, path: str) -> str:
        """The PATH with the loopback ssh ahead of `path`, written once."""
        local, remote = self.root / "local-bin", self.root / "remote-bin"
        if not local.exists():
            local.mkdir()
            remote_bin(remote)
            executable(
                local / "ssh",
                FAKE_SSH.format(
                    root=self.root,
                    hosts=self.hosts,
                    path=shlex.quote(f"{remote}{os.pathsep}{path}"),
                    login=login_shell(local),
                ),
            )
        return f"{local}{os.pathsep}{path}"

    def session(self, daemon: Daemon, workspace: Path) -> str:
        session = operation_id()
        created = body(
            daemon,
            f"/sessions/{session}",
            {"kind": "new", "workspace": str(workspace), "provider_profile": PROFILE},
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        assert created["id"] == session
        return session

    def say(self, daemon: Daemon, session: str, words: str) -> None:
        daemon.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words},
            method="PUT",
        ).close()
        idle(daemon, session)

    def cell(self, daemon: Daemon, session: str, source: str) -> str:
        """Runs `source` as the model's next cell and answers its result."""
        marker = "versions cell " + operation_id()
        self.cells[marker] = source
        self.say(daemon, session, marker)
        results = [
            json.loads(part["value"])
            for entry in self.history(daemon, session)
            if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        assert results, f"no cell ran on {daemon.root.name}"
        assert results[-1]["status"] == "ok", results[-1]
        return results[-1]["output"]

    def history(self, daemon: Daemon, session: str) -> list[dict[str, Any]]:
        return body(daemon, f"/sessions/{session}/history")["items"]

    def deliver(self, daemon: Daemon, hook: str, secret: str, event: str) -> None:
        signature = (
            "sha256=" + hmac.new(secret.encode(), DELIVERY, hashlib.sha256).hexdigest()
        )
        assert daemon.base.startswith("http://"), daemon.base
        request = urllib.request.Request(
            "http://"
            + daemon.base.removeprefix("http://")
            + f"/extensions/webhooks/hooks/{hook}/deliveries",
            data=DELIVERY,
            headers={"X-Albedo-Signature": signature, "X-Albedo-Event-Id": event},
        )
        with urllib.request.build_opener().open(request, timeout=25) as response:
            assert response.status < 300

    def receipts(self, daemon: Daemon, hook: str) -> list[dict[str, Any]]:
        return body(
            daemon, f"/extensions/webhooks/hooks/{hook}/deliveries?state=delivered"
        )["items"]

    def populated(self, daemon: Daemon) -> tuple[str, Path, str]:
        """A session on `daemon` with a transcript, cells, a memory note, a
        work item, a vent, a delivered webhook letter, a schedule and a
        linked workspace: (session, workspace, hook)."""
        workspace = Path(tempfile.mkdtemp(prefix="workspace-", dir=self.root))
        other = Path(tempfile.mkdtemp(prefix="linked-", dir=self.root))
        session = self.session(daemon, workspace)
        self.say(daemon, session, "hello from the source")
        self.cell(
            daemon,
            session,
            f"memory.append({NOTE!r})\n"
            f"await work.create({WORK!r})\n"
            f"await paperclips.vent('harness', 'moved mid-copy', title={VENT!r})\n"
            "print('cell ran on the source')",
        )
        job = {
            "session_id": session,
            "kind": "recurring",
            "prompt": SCHEDULED,
            "delay_seconds": 3600,
            "every_seconds": 3600,
        }
        with daemon.api("/extensions/schedule/jobs", job) as response:
            assert response.status == 201
        created = body(
            daemon, "/extensions/webhooks/hooks", {"name": HOOK, "session_id": session}
        )
        hook, secret = created["resource"]["value"]["id"], created["secret"]
        self.deliver(daemon, hook, secret, "deploy-1")
        wait_for(
            lambda: self.receipts(daemon, hook),
            30,
            "the webhook letter was never delivered",
        )
        idle(daemon, session)
        self.link(daemon, workspace, other)
        return session, workspace, hook

    def link(self, daemon: Daemon, workspace: Path, other: Path) -> None:
        def group(path: Path) -> dict[str, Any]:
            query = urllib.parse.urlencode({"workspace": str(path)})
            return body(daemon, f"/extensions/links/groups?{query}")[
                "configuration_resource"
            ]

        mine, theirs = group(workspace), group(other)
        body(
            daemon,
            mine["url"],
            {"other_workspace": str(other), "other_etag": theirs["etag"]},
            headers={"If-Match": mine["etag"]},
        )

    def move(
        self, source: Daemon, session: str, target: str
    ) -> tuple[str, dict[str, Any]]:
        transfer = operation_id()
        start_move(source, session, transfer, target)
        return transfer, settled_move(source, transfer, 120)

    def read(self, daemon: Daemon, transfer: str) -> dict[str, Any]:
        return read_move(daemon, transfer)

    def preflight(self, source: Daemon, session: str, target: str) -> dict[str, Any]:
        return preflight(source, session, target)

    def moves_and_works(self, source: Daemon, target: Daemon, host: str) -> None:
        session, _workspace, hook = self.populated(source)
        destination = Path(tempfile.mkdtemp(prefix="moved-", dir=self.root))
        where = f"{host}:{destination}"
        found = self.preflight(source, session, where)
        assert found["available"], found

        transfer, move = self.move(source, session, where)
        assert move["state"] == "checklist", move
        kinds = {binding["kind"] for binding in move["bindings"]}
        assert kinds == {"schedule", "webhook"}, move["bindings"]
        finished = body(source, f"/transfers/{transfer}/finish", {})
        assert finished["state"] == "active", finished
        assert finished["error"] is None

        # The source copy refuses input and says where it went.
        with pytest.raises(urllib.error.HTTPError) as refused:
            source.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {"kind": "message", "text": "still here?"},
                method="PUT",
            )
        assert refused.value.code == 409
        assert json.load(refused.value)["code"] == "session_moved"

        # The target runs the session with everything it carried.
        arrived = body(target, f"/sessions/{session}?tail=0")
        assert arrived["workspace"] == str(destination)
        assert arrived["moved"] is None
        said = json.dumps(self.history(target, session))
        assert "hello from the source" in said
        assert "cell ran on the source" in said
        assert f"webhook {HOOK} #" in said
        [receipt] = self.receipts(target, hook)
        assert receipt["delivered_at"] is not None
        assert receipt["session_id"] == session
        jobs = body(target, f"/extensions/schedule/jobs?session_id={session}")
        assert [job["value"]["prompt"] for job in jobs["items"]] == [SCHEDULED]
        output = self.cell(
            target,
            session,
            "print('cell ran on the target')\n"
            f"print(memory.grep({NOTE!r}))\n"
            "print(sorted(i.title for i in await work.list()))\n"
            "print([v['title'] for v in await paperclips.list()])",
        )
        assert "cell ran on the target" in output
        assert NOTE in output
        assert repr([WORK]) in output
        assert VENT in output
        self.say(target, session, "and a turn on the target")


def test_a_session_moves_from_the_reference_to_this_daemon() -> None:
    with Versions() as versions:
        ref_protocol = body(versions.reference, "/transfers/protocol")["protocol"]
        cur_protocol = body(versions.current, "/transfers/protocol")["protocol"]
        if ref_protocol != cur_protocol:
            session = versions.session(
                versions.reference,
                Path(tempfile.mkdtemp(prefix="workspace-", dir=versions.root)),
            )
            destination = Path(tempfile.mkdtemp(prefix="moved-", dir=versions.root))
            found = versions.preflight(
                versions.reference, session, f"current:{destination}"
            )
            assert not found["available"], found
            pytest.skip(
                f"reference daemon speaks transfer protocol {ref_protocol}, "
                f"current speaks {cur_protocol}; bump test/reference-daemon.sh "
                "after merging"
            )
        versions.moves_and_works(versions.reference, versions.current, "current")

"""Find an unrelated session, send mail and recover a request across restarts.

Only two real daemons exercise the iroh return path and show whether a
queued letter survives both processes exiting. In nix develop, set
ALBEDO_TEST_DAEMON (snapshot launcher), ALBEDO_TEST_CLI and ALBEDO_IROH_BIN
to absolute paths, then run:

    python3 -m pytest test/manual/mesh/mail.py
"""

import os
import tempfile
from contextlib import ExitStack
from pathlib import Path
from textwrap import dedent
from typing import Any

import pytest

from harness import (
    Albedo,
    Reply,
    cell_result,
    conversation,
    fresh_prompt,
    is_note,
    python,
    text,
)
from manual.mesh import homes
from wait import wait_until


def prepare(app: Albedo) -> None:
    homes.prepare(app.daemon)


def check_cell(app: Albedo) -> None:
    messages = conversation(app.provider.requests[-1]["request"])
    last = next(m for m in reversed(messages) if not is_note(m))
    assert last.get("role") == "tool", last
    result = cell_result(last["content"])
    assert result["status"] == "ok", result


def run_cell(app: Albedo, session: str, code: str) -> None:
    def script(request: dict[str, Any]) -> Reply:
        if fresh_prompt(request).strip() == "run cell":
            return python(dedent(code))
        return text("done")

    app.provider.script = script
    app.prompt(session, "run cell").close()
    app.idle(session)
    check_cell(app)


def receive(app: Albedo, session: str, sender: str, body: str) -> None:
    def letters() -> list[str]:
        prompts = (fresh_prompt(item["request"]) for item in app.provider.requests)
        return [p for p in prompts if "<mail " in p and body in p]

    wait_until(letters, 60, f"{session} never received {body!r}")
    app.idle(session)
    (letter,) = letters()
    assert f'session="{sender}"' in letter, letter


def test_mail_to_an_unrelated_session(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in ("ALBEDO_TEST_DAEMON", "ALBEDO_TEST_CLI", "ALBEDO_IROH_BIN"):
        assert Path(os.environ[name]).is_absolute(), f"set {name} to a prebuilt path"
    assert not os.environ.get("ALBEDO_E2E_DAEMON_ENV")
    monkeypatch.setattr(tempfile, "tempdir", "/tmp")
    with (
        Albedo(name="a", prepare=prepare) as source,
        Albedo(name="b", prepare=prepare) as target,
        ExitStack() as cleanup,
    ):
        for app in (source, target):
            cleanup.callback(app.cli, "daemon", "--stop")
        desk = homes.enroll(source.daemon, target.daemon, "desk")
        hub = homes.request(source.daemon, "machines")["self"]["id"]
        sender = source.session(name="editor")
        recipient = target.session(name="reviewer")
        address = f"{desk}~{recipient}"
        reply_to = f"{hub}~{sender}"
        target.prompt(recipient, "review the moonstone changes").close()
        target.idle(recipient)

        run_cell(
            source,
            sender,
            f"""
            ids = [agent.id for agent in await agents.sessions()]
            assert sorted(ids) == sorted([{sender!r}, {address!r}]), ids
            reviewer, = await agents.sessions(query='moonstone')
            assert reviewer.id == {address!r}, reviewer
            assert reviewer.machine == "desk", reviewer
            local, = await agents.sessions(machine="local")
            assert local.id == {sender!r}, local
            peer, = await agents.sessions(machine="desk")
            assert peer.id == reviewer.id, peer
            assert not await agents.sessions(machine="desk", offset=1)
            assert [a.id for a in await agents.sessions(limit=1, offset=1)] == ids[1:]
            assert 'moonstone' in reviewer.matches[0]['preview'], reviewer.matches
            sent = await mail.submit(reviewer, 'draft ready')
            assert sent.to == reviewer.id, sent
            """,
        )
        receive(target, recipient, reply_to, "draft ready")

        def while_offline(_: Albedo) -> None:
            run_cell(
                source,
                sender,
                """
                receipt = await mail.request(reviewer.id, 'approved?')
                assert receipt.status == 'queued' and receipt.forwarding, receipt
                assert receipt.to == reviewer.id, receipt
                """,
            )
            source.restart()
            run_cell(
                source,
                sender,
                f"""
                pending = await mail.open()
                request, = pending['awaiting']
                assert request['session'] == {address!r}, pending
                assert request['preview'] == 'approved?', pending
                """,
            )

        def reviewer(request: dict[str, Any]) -> Reply:
            if 'kind="request"' not in fresh_prompt(request):
                return text("done")
            return python(
                dedent(f"""
                    pending = await mail.open()
                    request, = pending['owed']
                    assert request['session'] == {reply_to!r}, pending
                    await mail.submit(request['session'], 'approved as written')
                    assert not (await mail.open())['owed']
                    """)
            )

        target.provider.script = reviewer
        target.restart(prepare=while_offline)
        receive(target, recipient, reply_to, "approved?")
        check_cell(target)
        receive(source, sender, address, "approved as written")
        run_cell(source, sender, "assert not (await mail.open())['awaiting']")

        # A request larger than the ordinary HTTP limit still gets a reply
        # when the recipient finishes without explicitly sending a letter.
        target.provider.script = lambda _: text("automatic response")
        run_cell(
            source,
            sender,
            f"await mail.request({address!r}, 'large probe:' + 'x' * 80_000)",
        )
        receive(target, recipient, reply_to, "large probe:")
        receive(source, sender, address, "automatic response")
        source.cli("revoke", "desk")
        run_cell(
            source,
            sender,
            f"""
            try:
                await mail.submit({address!r}, "must not be delivered")
            except MailError as error:
                assert 'revoked' in str(error), error
            else:
                raise AssertionError('revoked recipient was accepted')
        """,
        )

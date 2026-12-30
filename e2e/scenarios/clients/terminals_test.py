"""One interactive pseudo-terminal through its WebSocket: a real PTY the daemon
spawns, its input, resize, signal, scrollback on reconnect, restart, and
delete."""

import json
from contextlib import ExitStack
from typing import Any, override

from harness import Albedo
from scenario_support._ws_support import WebSocketClient
from wait import Deadline


class TerminalWebSocket(WebSocketClient):
    def __init__(
        self, app: Albedo, terminal_id: str, timeout: float = 20, **params: Any
    ) -> None:
        super().__init__(
            app,
            f"/terminals/{terminal_id}",
            timeout=timeout,
            params=params,
        )

    @override
    def receive_frame(
        self, timeout: float | Deadline | None = 10, max_frame_bytes: int | None = None
    ) -> tuple[int, bytes]:
        return super().receive_frame(timeout=timeout, max_frame_bytes=max_frame_bytes)


def _read_output_until(
    ws: TerminalWebSocket,
    needle: bytes,
    timeout: float = 10.0,
) -> bytes:
    output = bytearray()
    deadline = Deadline(timeout)
    while deadline.remaining():
        try:
            opcode, chunk = ws.receive_frame(timeout=deadline)
        except TimeoutError:
            break
        if opcode == 2:
            output.extend(chunk)
            if needle in output:
                break
    return bytes(output)


def _next_text_json(ws: TerminalWebSocket) -> dict[str, Any]:
    while True:
        opcode, payload = ws.receive_frame()
        if opcode == 1:
            return json.loads(payload.decode("utf-8"))


def test_terminal_session_io_and_lifecycle() -> None:
    with Albedo(providers={}) as app, ExitStack() as cleanup:
        tid = "term-test-1"
        ws = TerminalWebSocket(app, tid, cols=80, rows=24, shell="/bin/sh")
        cleanup.callback(ws.close)

        # 1. Expect initial ready frame (text)
        opcode, payload = ws.receive_frame()
        assert opcode == 1
        ready = json.loads(payload.decode("utf-8"))
        assert ready["type"] == "ready", f"terminal returned error: {ready}"
        assert ready["id"] == tid
        assert ready["cols"] == 80
        assert ready["rows"] == 24
        assert ready["state"] == "running"
        assert ready["history"] == 0

        # 2. Send command to PTY and read output frames until our string appears
        ws.send_bytes(b"echo ALBEDO_TERM_OK\r\n")
        assert b"ALBEDO_TERM_OK" in _read_output_until(ws, b"ALBEDO_TERM_OK")

        # 3. Test resize command
        ws.send_text(type="resize", cols=100, rows=30)
        ws.send_bytes(b"stty size\r\n")
        assert b"30 100" in _read_output_until(ws, b"30 100")

        # 4. Wait for the shell to reclaim the terminal after SIGINT. Split
        # the prompt so the echoed command cannot satisfy the wait.
        ws.send_bytes(
            b"PS1='AFTER_'SIGINT; sh -c 'printf \"%s_%s\\n\" CAT READY; exec cat'\r"
        )
        assert b"CAT_READY" in _read_output_until(ws, b"CAT_READY")
        ws.send_text(type="signal", signal="SIGINT")
        assert b"AFTER_SIGINT" in _read_output_until(ws, b"AFTER_SIGINT")
        ws.close()

        # 5. Reconnect to the same terminal: scrollback history should be preserved
        ws2 = TerminalWebSocket(app, tid, shell="/bin/sh")
        cleanup.callback(ws2.close)
        opcode, payload = ws2.receive_frame()
        assert opcode == 1
        ready2 = json.loads(payload.decode("utf-8"))
        assert ready2["id"] == tid

        # Following frame is binary history, as long as ready said, so the
        # client can tell it from live output and not answer its old queries.
        opcode, history = ws2.receive_frame()
        assert opcode == 2
        assert b"ALBEDO_TERM_OK" in history
        assert ready2["history"] == len(history)

        # 6. Test in-stream restart
        observer = TerminalWebSocket(app, tid, shell="/bin/sh")
        cleanup.callback(observer.close)
        assert observer.receive_frame()[0] == 1
        assert observer.receive_frame()[0] == 2

        ws2.send_text(type="restart", cols=80, rows=24)
        restarted = _next_text_json(ws2)
        assert restarted["type"] == "ready"
        assert restarted["id"] == tid
        assert restarted["flow"] != ready2["flow"]

        observer_event = _next_text_json(observer)
        assert observer_event["type"] == "closed"
        ws2.close()

        # 7. Explicit delete endpoint
        with app.api(f"/terminals/{tid}", method="DELETE") as resp:
            assert resp.status == 200
            res = json.load(resp)
            assert res["closed"] == tid

        # 8. Connecting after deletion gives fresh terminal with no old history
        ws3 = TerminalWebSocket(app, tid, shell="/bin/sh")
        cleanup.callback(ws3.close)
        opcode, payload = ws3.receive_frame()
        assert opcode == 1
        ready3 = json.loads(payload.decode("utf-8"))
        assert ready3["type"] == "ready"
        ws3.send_text(type="parsed", flow=ready3["flow"], bytes=0)
        ws3.send_bytes(b"echo FRESH_AFTER_DELETE\r\n")
        fresh_out = _read_output_until(ws3, b"FRESH_AFTER_DELETE")
        assert b"FRESH_AFTER_DELETE" in fresh_out
        assert b"AFTER_SIGINT" not in fresh_out
        _drain_with_receipts(ws3, ready3["flow"], len(fresh_out))
        ws3.close()


def _drain_with_receipts(ws: TerminalWebSocket, flow: int, received: int) -> None:
    # A full viewer must stop the real PTY, not the socket's control path.
    ws.send_bytes(b"printf '%0196608d' 0; exit\r")
    output = bytearray()
    paused = False
    while True:
        opcode, data = ws.receive_frame()
        if opcode == 1:
            assert json.loads(data)["type"] == "exit"
            break
        output.extend(data)
        received += len(data)
        if not paused and received >= 163840:
            ws.send_text(type="ping")
            opcode, reply = ws.receive_frame()
            assert opcode == 1 and json.loads(reply)["type"] == "pong"
            ws.send_text(type="parsed", flow=flow, bytes=received)
            paused = True
    assert b"0" * 196608 in output

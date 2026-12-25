"""The kernel's cua binding against a fake cua-driver, in process.

The defects: calls that reach the driver under another driver session than
the one `close` ends, a reopened driver that keeps the old session, a missing
explicit executable that falls back to another one, configuration from the
environment ignored, a helper that builds the wrong tool arguments, a
structured refusal that loses its code and details, screenshots that are not
attached to the cell, and a method that forwards its `locals()` by name to a
method whose parameters no longer match. The binding starts the driver itself
as a stdio subprocess and talks to the daemon only for settings, hooks and
attachments, all of which it skips or fails open without a host, so neither
a daemon nor a kernel adds anything.
"""

import asyncio
import base64
import contextlib
import inspect
import json
import os
import struct
import tempfile
import zlib
from collections.abc import Callable
from pathlib import Path
from typing import Any, Self, cast, override

from albedo_plugins import cua as cua_module
from albedo_plugins.cua import Cua, CuaError, Observation, Window, cua, find
from albedo_plugins.cua import api as cua_api


def png_bytes(width: int, height: int) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    rows = b"".join(b"\x00" + b"\x20\x60\xa0" * width for _ in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows))
        + chunk(b"IEND", b"")
    )


WINDOW_PNG = png_bytes(16, 12)
WINDOW_PNG_B64 = base64.b64encode(WINDOW_PNG).decode("ascii")
# A cell attaches an image once, so the zoom must differ from the window shot.
ZOOM_PNG = png_bytes(8, 4)
ZOOM_PNG_B64 = base64.b64encode(ZOOM_PNG).decode("ascii")

FAKE_DRIVER = f"""#!/usr/bin/env python3
import base64
import json
from pathlib import Path
import sys

PNG = base64.b64decode({WINDOW_PNG_B64!r})
ZOOM_PNG_B64 = {ZOOM_PNG_B64!r}
LOG = Path(sys.argv[0]).with_name("calls.jsonl")
SOCKET = sys.argv[sys.argv.index("--socket") + 1] if "--socket" in sys.argv else None

def record(entry):
    with LOG.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry) + "\\n")

def ok(req_id, structured=None, text_msg="ok", image_b64=None):
    content = [{{"type": "text", "text": text_msg}}]
    if image_b64 is not None:
        content.append({{"type": "image", "mimeType": "image/png", "data": image_b64}})
    result = {{"content": content, "isError": False}}
    if structured is not None:
        result["structuredContent"] = structured
    return {{"jsonrpc": "2.0", "id": req_id, "result": result}}

def err(req_id, code, message, extra=None):
    structured = {{"code": code, "effect": "refused", **(extra or {{}})}}
    return {{
        "jsonrpc": "2.0",
        "id": req_id,
        "result": {{
            "content": [{{"type": "text", "text": message}}],
            "isError": True,
            "structuredContent": structured,
        }},
    }}

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    req = json.loads(line)
    req_id = req.get("id")
    method = req.get("method")
    params = req.get("params") or {{}}
    record({{"method": method, "params": params, "socket": SOCKET}})
    if method == "initialize":
        resp = {{
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {{
                "protocolVersion": "2025-06-18",
                "capabilities": {{"tools": {{}}}},
                "serverInfo": {{"name": "cua-driver", "version": "0.35.2"}},
            }},
        }}
    elif method == "tools/list":
        resp = {{
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {{
                "tools": [
                    {{
                        "name": "list_apps",
                        "description": "List apps",
                        "inputSchema": {{"type": "object"}},
                    }},
                    {{
                        "name": "get_window_state",
                        "description": "Observe window",
                        "inputSchema": {{"type": "object"}},
                    }},
                ]
            }},
        }}
    elif method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {{}}
        if name == "list_apps":
            resp = ok(
                req_id,
                {{
                    "apps": [
                        {{
                            "pid": 4242,
                            "name": "Calculator",
                            "bundle_id": "com.apple.calculator",
                            "running": True,
                            "active": False,
                        }}
                    ]
                }},
            )
        elif name == "list_windows":
            resp = ok(
                req_id,
                {{
                    "windows": [
                        {{
                            "window_id": 101,
                            "pid": args.get("pid") or 4242,
                            "app_name": "Calculator",
                            "title": "Calculator",
                            "bounds": {{"x": 10, "y": 20, "width": 300, "height": 400}},
                            "is_on_screen": True,
                            "z_index": 1,
                        }}
                    ]
                }},
            )
        elif name == "launch_app":
            resp = ok(
                req_id,
                {{
                    "pid": 4242,
                    "bundle_id": args.get("bundle_id") or "com.apple.calculator",
                    "name": args.get("name") or "Calculator",
                    "windows": [{{"window_id": 101, "title": "Calculator"}}],
                }},
            )
        elif name in ("get_window_state", "get_desktop_state"):
            out_file = args.get("screenshot_out_file")
            if out_file:
                Path(out_file).write_bytes(PNG)
            resp = ok(
                req_id,
                {{
                    "pid": args.get("pid", 4242),
                    "window_id": args.get("window_id", 101),
                    "snapshot_id": "s0000002a",
                    "app_name": "Calculator",
                    "window_title": "Calculator",
                    "screenshot_width": 16,
                    "screenshot_height": 12,
                    "screenshot_file_path": out_file,
                    "elements": [
                        {{
                            "element_index": 0,
                            "element_token": "s0000002a:0",
                            "role": "window",
                            "label": "Calculator",
                            "depth": 0,
                            "enabled": True,
                        }},
                        {{
                            "element_index": 1,
                            "element_token": "s0000002a:1",
                            "role": "button",
                            "label": "Seven",
                            "value": "7",
                            "depth": 1,
                            "enabled": True,
                            "screenshot_frame": {{"x": 4, "y": 6, "w": 8, "h": 4}},
                        }},
                        {{
                            "element_index": 2,
                            "element_token": "s0000002a:2",
                            "role": "textfield",
                            "label": "Display",
                            "value": "42",
                            "depth": 1,
                            "enabled": True,
                        }},
                    ],
                }},
            )
        elif name == "zoom":
            resp = ok(
                req_id,
                {{
                    "tool": "zoom",
                    "args": args,
                    "width": 8,
                    "height": 4,
                    "format": "png",
                }},
                image_b64=ZOOM_PNG_B64,
            )
        elif (
            name == "click"
            and args.get("delivery_mode") == "background"
            and args.get("x") == 999
        ):
            resp = err(
                req_id,
                "background_unavailable",
                "target is occluded at (999, 999)",
                {{"escalation": {{"recommended": "foreground"}}}},
            )
        elif name == "verify_state":
            resp = ok(
                req_id,
                {{"status": "satisfied", "predicates": [{{"outcome": "satisfied"}}]}},
            )
        else:
            resp = ok(
                req_id,
                {{
                    "tool": name,
                    "args": args,
                    "effect": "confirmed",
                    "route": "accessibility",
                }},
            )
    else:
        resp = {{
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {{"code": -32601, "message": "not found"}},
        }}
    sys.stdout.write(json.dumps(resp) + "\\n")
    sys.stdout.flush()
"""


class Plugin(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            directory = tempfile.TemporaryDirectory()
            self.callback(directory.cleanup)
            self.workspace = Path(directory.name)
            self.driver = self.workspace / "bin" / "cua-driver"
            self.driver.parent.mkdir()
            self.driver.write_text(FAKE_DRIVER, encoding="utf-8")
            self.driver.chmod(0o755)
            self.attached: list[bytes] = []
            cua_module.configured.clear()
            previous = cua_module._STATE.attach_media

            def attach(raw: bytes) -> str:
                self.attached.append(raw)
                return "attached"

            cua_module._STATE.attach_media = attach
            self.callback(setattr, cua_module._STATE, "attach_media", previous)
            self.callback(cua_module.configured.clear)
        except BaseException:
            self.close()
            raise
        return self

    def calls(self) -> list[dict[str, Any]]:
        log = self.driver.with_name("calls.jsonl").read_text(encoding="utf-8")
        return [json.loads(line) for line in log.splitlines() if line.strip()]


def test_calls_use_the_driver_session_that_close_ends() -> None:
    with Plugin() as plugin:

        async def drive() -> None:
            cua.configure(executable=str(plugin.driver))
            await cua.call("health_report")
            await cua.health()
            await cua.call("health_report", session="caller-session")
            await cua.call("list_apps")
            await cua.close()
            await cua.health()
            await cua.call("health_report")
            await cua.close()

        asyncio.run(drive())
        entries = plugin.calls()
        assert sum(e["method"] == "initialize" for e in entries) == 2
        calls = [e["params"] for e in entries if e["method"] == "tools/call"]
        assert [call["name"] for call in calls] == [
            "health_report",
            "health_report",
            "health_report",
            "list_apps",
            "end_session",
            "health_report",
            "health_report",
            "end_session",
        ]
        sessions = [call["arguments"].get("session") for call in calls]
        first, reopened = sessions[4], sessions[7]
        assert first
        assert reopened
        assert first != reopened
        assert sessions == [
            first,
            first,
            "caller-session",
            None,
            first,
            reopened,
            reopened,
            reopened,
        ]


def _exercise_configuration(api: Any, driver_bin: Path, workspace: Path) -> None:
    # Missing explicit binary fails closed without falling back
    try:
        api.configure(executable=str(workspace / "bin" / "missing-driver"))
    except CuaError as error:
        assert error.code == "executable_not_found", error.to_dict()
    else:
        raise AssertionError("missing explicit binary should raise CuaError")

    os.environ["ALBEDO_CUA_DRIVER"] = str(driver_bin)
    os.environ["ALBEDO_CUA_SOCKET"] = "/tmp/env-api.sock"
    env_cfg = api.configure()
    assert env_cfg.executable == str(driver_bin.resolve()), env_cfg
    assert env_cfg.socket == "/tmp/env-api.sock", env_cfg
    del os.environ["ALBEDO_CUA_DRIVER"]
    del os.environ["ALBEDO_CUA_SOCKET"]

    cfg = api.configure(executable=str(driver_bin), socket="/tmp/fake-api.sock")
    assert cfg.executable == str(driver_bin.resolve()), cfg
    assert cfg.socket == "/tmp/fake-api.sock", cfg


async def _exercise_window_actions(api: Any) -> Any:
    tools = await api.tools()
    assert [t.name for t in tools] == ["list_apps", "get_window_state"], tools

    apps = await api.apps()
    assert len(apps) == 1
    assert apps[0].pid == 4242, apps

    launched = await api.launch("com.apple.calculator")
    assert launched.pid == 4242, launched
    assert launched.window_id == 101, launched
    assert launched.bundle_id == "com.apple.calculator", launched

    wins = await api.windows(launched)
    assert len(wins) == 1
    assert wins[0].window_id == 101, wins

    win = await api.window("Calculator")
    assert win.pid == 4242, win
    assert win.window_id == 101, win

    snap = await win.observe()
    rendered = snap.render()
    assert rendered == api.render(snap), rendered
    assert "Snapshot s0000002a" in rendered, rendered
    assert '[s0000002a:1] button "Seven"' in rendered, rendered

    found_btns = snap.find(role="button")
    assert len(found_btns) == 1, found_btns
    assert found_btns[0].element_token == "s0000002a:1", found_btns

    btn = snap.one(role="button", label="Seven")
    assert btn.element_token == "s0000002a:1", btn

    clicked = await win.click(btn)
    assert clicked.args.element_token == "s0000002a:1", clicked
    assert clicked.args.delivery_mode == "background", clicked
    assert clicked.args.target == {
        "kind": "window",
        "pid": 4242,
        "window_id": 101,
    }, clicked

    dclicked = await win.double_click(btn)
    assert dclicked.tool == "double_click", dclicked
    assert dclicked.args.element_token == "s0000002a:1", dclicked

    # An extra option passes through `Window`, `Cua` and `_secondary_click`.
    rclicked = await win.right_click(10, 20, trace_id="r1")
    assert rclicked.tool == "right_click", rclicked
    assert rclicked.args.window_id == 101, rclicked
    assert rclicked.args.trace_id == "r1", rclicked

    typed = await win.type_text(btn, "42")
    assert typed.args.text == "42", typed
    assert typed.args.element_token == "s0000002a:1", typed

    val_set = await win.set_value(btn, "84")
    assert val_set.args.value == "84", val_set
    assert val_set.args.pid == 4242, val_set
    assert val_set.args.element_token == "s0000002a:1", val_set

    keyed = await win.press_key("Return", modifiers=["shift"])
    assert keyed.args.key == "Return", keyed
    assert keyed.args.modifiers == ["shift"], keyed

    chord = await win.hotkey("cmd", "s")
    assert chord.args["keys"] == ["cmd", "s"], chord

    menu_res = await win.menu("View", "Scientific")
    assert menu_res.args.path == ["View", "Scientific"], menu_res

    frame_res = await win.frame(0, 0, 400, 500)
    assert frame_res.args.width == 400, frame_res
    assert frame_res.args.height == 500, frame_res

    zoomed = await win.zoom(0, 0, 8, 4)
    assert zoomed.tool == "zoom", zoomed
    assert zoomed.args.window_id == 101, zoomed
    assert zoomed.args.x2 == 8, zoomed

    focused = await win.focus()
    assert focused.tool == "bring_to_front", focused
    assert focused.args.pid == 4242, focused
    assert focused.args.window_id == 101, focused
    return win


async def _exercise_system_and_errors(api: Any, win: Any, workspace: Path) -> None:
    cb_r = await api.clipboard()
    assert cb_r.tool == "clipboard_read", cb_r
    assert cb_r.args.include_text is True, cb_r
    cb_w = await api.clipboard("hello clipboard")
    assert cb_w.tool == "clipboard_write", cb_w
    assert cb_w.args.text == "hello clipboard", cb_w

    perms = await api.permissions()
    assert perms.tool == "check_permissions", perms
    assert perms.args.prompt is False, perms
    hlth = await api.health(include=["accessibility"])
    assert hlth.tool == "health_report", hlth
    assert hlth.args.include == ["accessibility"], hlth

    rec_dir = str(workspace / "rec")
    rec_start = await api.start_recording(rec_dir, record_video=True)
    assert rec_start.tool == "start_recording", rec_start
    assert rec_start.args.output_dir == rec_dir, rec_start
    assert rec_start.args.record_video is True, rec_start
    rec_st = await api.recording_state()
    assert rec_st.tool == "get_recording_state", rec_st
    rec_stop = await api.stop_recording()
    assert rec_stop.tool == "stop_recording", rec_stop

    verified = await win.verify(
        {
            "element": {
                "selector": {"label_contains": "Display"},
                "value_equals": "42",
            }
        },
    )
    assert verified.status == "satisfied", verified

    killed = await win.kill()
    assert killed.tool == "kill_app", killed
    assert killed.args.pid == 4242, killed

    # A structured refusal keeps its code and escalation details.
    try:
        await win.click(999, 999)
    except CuaError as error:
        assert error.code == "background_unavailable", error.to_dict()
        assert (
            cast("Any", error.details)["escalation"]["recommended"] == "foreground"
        ), error.to_dict()
    else:
        raise AssertionError("expected background_unavailable CuaError")


def test_helpers_send_their_tool_arguments_and_attach_screenshots() -> None:
    with Plugin() as plugin:
        driver_bin = plugin.driver
        workspace = plugin.workspace

        async def drive() -> None:
            # Results are records the binding builds at runtime.
            api: Any = cua
            try:
                _exercise_configuration(api, driver_bin, workspace)
                win = await _exercise_window_actions(api)
                await _exercise_system_and_errors(api, win, workspace)
            finally:
                await api.close()

        asyncio.run(drive())
        assert plugin.attached == [WINDOW_PNG, ZOOM_PNG]
        calls = plugin.calls()
        assert calls[0]["method"] == "initialize"
        assert calls[0]["socket"] == "/tmp/fake-api.sock"
        assert calls[-1]["params"].get("name") == "end_session"


def _parameters(
    method: Callable[..., object], skip: int
) -> dict[str, inspect.Parameter]:
    return dict(list(inspect.signature(method).parameters.items())[skip:])


def test_forwarded_parameters_match_the_method_they_reach() -> None:
    # These methods pass their `locals()` on by name, so a parameter that
    # differs on one side only fails when a cell calls it: no type checker
    # sees the call.
    windows = [
        (method, getattr(Cua, name), 2)
        for name, method in vars(Window).items()
        if inspect.iscoroutinefunction(method)
        and cua_api._on_window.__name__ in method.__code__.co_names
    ]
    assert windows
    forwards = [
        (Observation.find, find, 1),
        (Cua.double_click, Cua._secondary_click, 2),
        (Cua.right_click, Cua._secondary_click, 2),
        *windows,
    ]
    for caller, callee, skip in forwards:
        given, accepted = _parameters(caller, 1), _parameters(callee, skip)
        drift = [p for name, p in given.items() if accepted.get(name) != p]
        assert not drift, (caller.__qualname__, drift)
        required = {
            name
            for name, p in accepted.items()
            if p.default is p.empty and p.kind not in (p.VAR_POSITIONAL, p.VAR_KEYWORD)
        }
        assert required <= given.keys(), (caller.__qualname__, required)
        # Any other local would be passed on with the parameters.
        assert caller.__code__.co_nlocals == len(given) + 1, caller.__qualname__

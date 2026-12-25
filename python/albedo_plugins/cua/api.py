"""Public `cua` namespace binding, `Window` handles, and plugin setup."""

import asyncio
import functools
import os
import sys
from collections.abc import Callable, Mapping, Sequence
from typing import Unpack, override
lazy import tempfile

import albedo_trace
from albedo_api import PythonApi, Record
from albedo_api import nested_record as _record
from albedo_plugins.cua.driver import (
    CALL_TIMEOUT,
    CLIENT,
    attach_from_result,
    configured,
    default_delivery,
    extract_element_token,
    pid_and_optional_wid,
    prepare_screenshot_path,
    resolve_config,
    resolve_path,
    target_spec,
    window_ids,
)
from albedo_plugins.cua.observation import (
    ElementQuery,
    Observation,
    as_observation,
    find,
    one,
    render,
    text_matches,
)
from albedo_plugins.cua_context import STATE, CuaError
lazy from albedo_plugins import cua_spaces

_PACKAGE = "albedo_plugins.cua"


class Window(Record):
    """A desktop window handle (`pid` + `window_id`) with bound observation
    and action methods."""

    @property
    def pid(self) -> int:
        return int(self["pid"])

    @property
    def window_id(self) -> int:
        return int(self["window_id"])

    async def observe(
        self,
        *,
        query: str | None = None,
        include_screenshot: bool = True,
        include_accessibility_tree: bool = True,
        tree_format: str = "elements",
        max_elements: int | None = None,
        max_depth: int | None = None,
        max_image_dimension: int | None = None,
        since: str | None = None,
        screenshot_out_file: str | os.PathLike[str] | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Observation:
        return await cua.observe(
            self,
            query=query,
            include_screenshot=include_screenshot,
            include_accessibility_tree=include_accessibility_tree,
            tree_format=tree_format,
            max_elements=max_elements,
            max_depth=max_depth,
            max_image_dimension=max_image_dimension,
            since=since,
            screenshot_out_file=screenshot_out_file,
            timeout=timeout,
        )

    async def zoom(
        self,
        x1: float,
        y1: float,
        x2: float,
        y2: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.zoom(self, x1, y1, x2, y2, timeout=timeout)

    async def focus(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.focus(self, timeout=timeout)

    async def kill(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.kill(self, timeout=timeout)

    async def click(
        self,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        button: str | None = None,
        count: int | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.click(
            self,
            element_or_x,
            y,
            element_token=element_token,
            button=button,
            count=count,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def double_click(
        self,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.double_click(
            self,
            element_or_x,
            y,
            element_token=element_token,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def right_click(
        self,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.right_click(
            self,
            element_or_x,
            y,
            element_token=element_token,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def move(
        self,
        x: float,
        y: float,
        *,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.move(self, x, y, timeout=timeout, **options)

    async def drag(
        self,
        from_x: float,
        from_y: float,
        to_x: float,
        to_y: float,
        *,
        delivery_mode: str | None = None,
        duration_ms: int | None = None,
        steps: int | None = None,
        button: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.drag(
            self,
            from_x,
            from_y,
            to_x,
            to_y,
            delivery_mode=delivery_mode,
            duration_ms=duration_ms,
            steps=steps,
            button=button,
            timeout=timeout,
            **options,
        )

    async def scroll(
        self,
        x: float,
        y: float,
        direction: str = "down",
        *,
        amount: int | None = None,
        by: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.scroll(
            self,
            x,
            y,
            direction,
            amount=amount,
            by=by,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def type_text(
        self,
        text_or_element: object,
        text: str | None = None,
        *,
        element: object = None,
        element_token: str | None = None,
        x: float | None = None,
        y: float | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        if text is not None and element is None and element_token is None:
            actual_text = text
            actual_element = text_or_element
        else:
            actual_text = str(text_or_element)
            actual_element = element
        return await cua.type_text(
            self,
            actual_text,
            element=actual_element,
            element_token=element_token,
            x=x,
            y=y,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def set_value(
        self,
        value_or_element: object,
        value: str | None = None,
        *,
        element: object = None,
        element_token: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        if value is not None and element is None and element_token is None:
            actual_value = value
            actual_element = value_or_element
        else:
            actual_value = str(value_or_element)
            actual_element = element
        return await cua.set_value(
            self,
            actual_value,
            element=actual_element,
            element_token=element_token,
            timeout=timeout,
            **options,
        )

    async def press_key(
        self,
        key: str,
        *,
        modifiers: list[str] | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.press_key(
            self,
            key,
            modifiers=modifiers,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def hotkey(
        self,
        *keys: str | list[str] | tuple[str, ...],
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        return await cua.hotkey(
            self,
            *keys,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def menu(
        self,
        *path: str | list[str] | tuple[str, ...],
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.menu(self, *path, timeout=timeout)

    async def frame(
        self,
        x: float,
        y: float,
        width: float,
        height: float,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.frame(self, x, y, width, height, timeout=timeout)

    async def verify(
        self,
        expect: Sequence[Mapping[str, object]] | Mapping[str, object],
        *,
        timeout_ms: int | None = None,
        stable_samples: int | None = None,
        include_screenshot: bool = False,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        return await cua.verify(
            self,
            expect,
            timeout_ms=timeout_ms,
            stable_samples=stable_samples,
            include_screenshot=include_screenshot,
            timeout=timeout,
        )


def _as_window(raw: Mapping[str, object]) -> Window:
    rec = _record(raw)
    return Window(rec if isinstance(rec, dict) else {})


def _given(**values: object) -> dict[str, object]:
    """The tool arguments a caller set: None means the driver's default."""
    return {key: value for key, value in values.items() if value is not None}


def _opt[V, T](convert: Callable[[V], T], value: V | None) -> T | None:
    return None if value is None else convert(value)


def _mode(spec: Mapping[str, object], delivery_mode: str | None) -> str | None:
    return _opt(lambda mode: default_delivery(spec, mode), delivery_mode)


def _strings(items: Sequence[object]) -> list[str]:
    return [str(item) for item in items]


def _flat(items: Sequence[str | list[str] | tuple[str, ...]]) -> list[str]:
    return [
        str(part)
        for item in items
        for part in (item if isinstance(item, (list, tuple)) else (item,))
    ]


async def _tool(
    tool: str,
    args: Mapping[str, object],
    timeout: float,
    *,
    session_scoped: bool = True,
) -> Record:
    _, result = await CLIENT.call_tool(
        tool, args, timeout=timeout, session_scoped=session_scoped
    )
    return result


def _point(
    tool: str,
    element_or_x: object,
    y: float | None,
    element_token: str | None,
    **with_coordinates: object,
) -> dict[str, object]:
    """The arguments that aim `tool` at an element token or at `(x, y)`.
    `with_coordinates` is sent only with x and y, never with a token."""
    token = element_token or extract_element_token(element_or_x)
    if token is not None:
        if y is not None:
            raise ValueError("cannot combine an element token with a y coordinate")
        return {"element_token": token}
    if (
        not isinstance(element_or_x, (int, float))
        or isinstance(element_or_x, bool)
        or y is None
    ):
        raise ValueError(
            f"{tool} requires an element_token (or element record) "
            "or x and y coordinates"
        )
    return {**with_coordinates, "x": float(element_or_x), "y": float(y)}


async def _snapshot(
    tool: str,
    args: dict[str, object],
    screenshot_out_file: str | os.PathLike[str] | None,
    default_name: str,
    *,
    include_screenshot: bool,
    timeout: float,
) -> Observation:
    """Run a state tool with a scratch screenshot path and attach the shot."""
    with albedo_trace.unobserved():
        scratch_dir = tempfile.TemporaryDirectory(prefix="albedo-cua-")
    try:
        with albedo_trace.unobserved():
            out_path = await asyncio.to_thread(
                prepare_screenshot_path,
                screenshot_out_file,
                scratch_dir.name,
                default_name,
                create_parent=include_screenshot,
            )
            if include_screenshot:
                args["screenshot_out_file"] = str(out_path)
        envelope, result = await CLIENT.call_tool(tool, args, timeout=timeout)
        if include_screenshot:
            attach_from_result(envelope, out_path)
            if screenshot_out_file is None and result.get(
                "screenshot_file_path"
            ) == str(out_path):
                result.pop("screenshot_file_path", None)
    finally:
        with albedo_trace.unobserved():
            scratch_dir.cleanup()
    return as_observation(result)


class Cua:
    """Native desktop GUI control backed by `cua-driver`, and Cua Spaces as
    `cua.spaces`."""

    @functools.cached_property
    def spaces(self) -> cua_spaces.Spaces:
        """Cua Spaces over cua-spacesd. Its module loads on first use: a
        session that drives the desktop need not pay for the Spaces client."""
        return cua_spaces.Spaces()

    def configure(
        self,
        *,
        executable: str | os.PathLike[str] | None = None,
        socket: str | os.PathLike[str] | None = None,
    ) -> Record:
        """Set or validate the `cua-driver` executable and optional daemon socket."""
        resolved_exec, resolved_socket = resolve_config(
            executable=executable, socket=socket
        )
        if executable is not None:
            configured["executable"] = resolved_exec
        if socket is not None:
            configured["socket"] = resolved_socket
        return Record({"executable": resolved_exec, "socket": resolved_socket})

    async def tools(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> list[Record]:
        """List the tools advertised by the running `cua-driver` MCP server."""
        result = await CLIENT.request("tools/list", {}, timeout=timeout)
        tools = result.get("tools")
        if not isinstance(tools, list):
            return []
        return [
            Record(
                {
                    "name": item.get("name", ""),
                    "description": item.get("description", ""),
                    "inputSchema": _record(item.get("inputSchema", {})),
                }
            )
            for item in tools
            if isinstance(item, dict)
        ]

    async def call(
        self,
        tool: str,
        arguments: Mapping[str, object] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
        **kwargs: object,
    ) -> Record:
        """Call any `cua-driver` tool by name; keyword arguments merge into
        `arguments`."""
        merged = {**(arguments or {}), **kwargs}
        envelope, record = await CLIENT.call_tool(
            tool,
            merged,
            timeout=timeout,
            session_scoped=tool not in ("list_apps", "list_windows", "list_sessions"),
        )
        attach_from_result(envelope)
        return record

    async def apps(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> list[Record]:
        """List running and launchable desktop applications (`list_apps`)."""
        result = await _tool("list_apps", {}, timeout, session_scoped=False)
        items = result.get("apps")
        return list(items) if isinstance(items, list) else []

    async def windows(
        self,
        pid: int | Mapping[str, object] | None = None,
        *,
        on_screen_only: bool | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> list[Window]:
        """List desktop windows as bound `Window` handles, optionally filtered
        to one `pid`."""
        args: dict[str, object] = {}
        if isinstance(pid, Mapping):
            pid_val = pid.get("pid")
            if isinstance(pid_val, (int, str)):
                args["pid"] = int(pid_val)
        elif pid is not None:
            args["pid"] = int(pid)
        args.update(_given(on_screen_only=_opt(bool, on_screen_only)))
        result = await _tool("list_windows", args, timeout, session_scoped=False)
        items = result.get("windows")
        if not isinstance(items, list):
            return []
        return [_as_window(item) for item in items if isinstance(item, dict)]

    @staticmethod
    def _window_matches(
        win: Window,
        *,
        window_id: int | None,
        query_app: str | None,
        title: str | None,
        exact: bool,
    ) -> bool:
        if window_id is not None and win.get("window_id") != int(window_id):
            return False
        win_app = str(win.get("app_name") or "")
        win_title = str(win.get("title") or "")
        if query_app is not None and not (
            text_matches(win_app, query_app, exact=exact)
            or text_matches(win_title, query_app, exact=exact)
        ):
            return False
        return text_matches(win_title, title, exact=exact)

    @staticmethod
    def _resolve_direct_window(
        target: object, window_id: int | None
    ) -> tuple[Window | None, int | None]:
        try:
            p, w = window_ids(target, window_id)
            base = dict(target) if isinstance(target, dict) else {}
            base["pid"] = p
            base["window_id"] = w
            return _as_window(base), None
        except ValueError, TypeError:
            if isinstance(target, dict) and isinstance(target.get("pid"), int):
                return None, int(target["pid"])
            if isinstance(target, int) and not isinstance(target, bool):
                return None, int(target)
            raise

    async def window(
        self,
        target: object = None,
        window_id: int | None = None,
        *,
        app: str | None = None,
        title: str | None = None,
        pid: int | None = None,
        on_screen_only: bool | None = None,
        exact: bool = False,
        timeout: float = CALL_TIMEOUT,
    ) -> Window:
        """Return a bound `Window` handle from a record, `(pid, window_id)`,
        or a window search."""
        if (
            target is not None
            and not isinstance(target, str)
            and title is None
            and app is None
            and pid is None
        ):
            direct, pid = self._resolve_direct_window(target, window_id)
            if direct is not None:
                return direct
        query_app = (
            app if app is not None else (target if isinstance(target, str) else None)
        )
        wins = await self.windows(pid, on_screen_only=on_screen_only, timeout=timeout)
        matches = [
            win
            for win in wins
            if self._window_matches(
                win,
                window_id=window_id,
                query_app=query_app,
                title=title,
                exact=exact,
            )
        ]
        if not matches:
            raise CuaError(
                "no matching window found",
                code="window_not_found",
                app=query_app,
                title=title,
                pid=pid,
                window_id=window_id,
            )
        return matches[0]

    async def launch(
        self,
        name_or_bundle_id: str | None = None,
        *,
        bundle_id: str | None = None,
        name: str | None = None,
        launch_path: str | None = None,
        urls: list[str] | None = None,
        creates_new_application_instance: bool | None = None,
        additional_arguments: list[str] | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Launch an application in the background without stealing focus
        (`launch_app`)."""
        args: dict[str, object] = dict(options)
        if name_or_bundle_id is not None:
            if (
                "." in name_or_bundle_id
                and " " not in name_or_bundle_id
                and not name_or_bundle_id.startswith("/")
                and not name_or_bundle_id.lower().endswith(".exe")
            ):
                args.setdefault("bundle_id", name_or_bundle_id)
            else:
                args.setdefault("name", name_or_bundle_id)
        args.update(
            _given(
                bundle_id=bundle_id,
                name=name,
                launch_path=launch_path,
                urls=_opt(list, urls),
                creates_new_application_instance=_opt(
                    bool, creates_new_application_instance
                ),
                additional_arguments=_opt(list, additional_arguments),
            )
        )
        result = await _tool("launch_app", args, timeout, session_scoped=False)
        if (
            isinstance(result.get("pid"), int)
            and isinstance(result.get("windows"), list)
            and len(result["windows"]) == 1
            and isinstance(result["windows"][0], dict)
            and isinstance(result["windows"][0].get("window_id"), int)
        ):
            enriched = dict(result)
            enriched.setdefault("window_id", int(result["windows"][0]["window_id"]))
            return _as_window(enriched)
        return result

    async def observe(
        self,
        window_or_pid: object,
        window_id: int | None = None,
        *,
        query: str | None = None,
        include_screenshot: bool = True,
        include_accessibility_tree: bool = True,
        tree_format: str = "elements",
        max_elements: int | None = None,
        max_depth: int | None = None,
        max_image_dimension: int | None = None,
        since: str | None = None,
        screenshot_out_file: str | os.PathLike[str] | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Observation:
        """Snapshot one window (`get_window_state`) and attach its screenshot
        to the cell."""
        pid, wid = window_ids(window_or_pid, window_id)
        args: dict[str, object] = {
            "pid": pid,
            "window_id": wid,
            "include_screenshot": bool(include_screenshot),
            "include_accessibility_tree": bool(include_accessibility_tree),
            "tree_format": tree_format,
            **_given(
                query=query,
                max_elements=_opt(int, max_elements),
                max_depth=_opt(int, max_depth),
                max_image_dimension=_opt(int, max_image_dimension),
                since=since,
            ),
        }
        return await _snapshot(
            "get_window_state",
            args,
            screenshot_out_file,
            "window.png",
            include_screenshot=bool(include_screenshot),
            timeout=timeout,
        )

    async def desktop(
        self,
        *,
        max_image_dimension: int | None = None,
        screenshot_out_file: str | os.PathLike[str] | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Observation:
        """Capture the primary desktop (`get_desktop_state`) and attach its
        screenshot."""
        args = _given(max_image_dimension=_opt(int, max_image_dimension))
        return await _snapshot(
            "get_desktop_state",
            args,
            screenshot_out_file,
            "desktop.png",
            include_screenshot=True,
            timeout=timeout,
        )

    async def zoom(
        self,
        target: object,
        x1: float,
        y1: float,
        x2: float,
        y2: float,
        *,
        window_id: int | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Crop `[x1, y1, x2, y2]` of a window at native retina resolution
        (`zoom`) and attach it."""
        pid, wid = window_ids(target, window_id)
        envelope, result = await CLIENT.call_tool(
            "zoom",
            {
                "pid": pid,
                "window_id": wid,
                "x1": float(x1),
                "y1": float(y1),
                "x2": float(x2),
                "y2": float(y2),
            },
            timeout=timeout,
        )
        attach_from_result(envelope)
        return result

    async def focus(
        self,
        target: object,
        *,
        window_id: int | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Bring an application or window to the foreground (`bring_to_front`)."""
        pid, wid = pid_and_optional_wid(target, window_id)
        return await _tool("bring_to_front", _given(pid=pid, window_id=wid), timeout)

    async def kill(
        self,
        target: object,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Terminate an application process by `pid` or window/app record
        (`kill_app`)."""
        pid, _ = pid_and_optional_wid(target)
        return await _tool("kill_app", {"pid": pid}, timeout)

    async def clipboard(
        self,
        text: str | None = None,
        *,
        include_text: bool = True,
        file_path: str | os.PathLike[str] | None = None,
        image_path: str | os.PathLike[str] | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Read the system clipboard (`clipboard_read`), or write `text` /
        `file_path` / `image_path` (`clipboard_write`)."""
        if text is None and file_path is None and image_path is None:
            args = {"include_text": bool(include_text)}
            return await _tool("clipboard_read", args, timeout)
        args = _given(text=_opt(str, text))
        if file_path is not None:
            args["file_path"] = await asyncio.to_thread(resolve_path, file_path)
        if image_path is not None:
            args["image_path"] = await asyncio.to_thread(resolve_path, image_path)
        return await _tool("clipboard_write", args, timeout)

    async def permissions(
        self,
        *,
        prompt: bool = False,
        probe_direct_capture: bool | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Inspect Accessibility and Screen Recording grants (`check_permissions`)."""
        args = _given(
            prompt=bool(prompt), probe_direct_capture=_opt(bool, probe_direct_capture)
        )
        return await _tool("check_permissions", args, timeout)

    async def health(
        self,
        *,
        include: list[str] | None = None,
        skip: list[str] | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Run `cua-driver` health checks (`health_report`)."""
        args = _given(include=_opt(_strings, include), skip=_opt(_strings, skip))
        return await _tool("health_report", args, timeout)

    async def start_recording(
        self,
        output_dir: str | os.PathLike[str],
        *,
        record_video: bool = False,
        include_accessibility_tree: bool = True,
        state_timeout_ms: int | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Start per-turn trajectory and optional ScreenCaptureKit MP4
        recording (`start_recording`)."""
        resolved_dir = await asyncio.to_thread(resolve_path, output_dir)
        args: dict[str, object] = {
            "output_dir": resolved_dir,
            "record_video": bool(record_video),
            "include_accessibility_tree": bool(include_accessibility_tree),
            **_given(state_timeout_ms=_opt(int, state_timeout_ms)),
        }
        return await _tool("start_recording", args, timeout)

    async def stop_recording(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Stop active trajectory/video recording and flush artifacts
        (`stop_recording`)."""
        return await _tool("stop_recording", {}, timeout)

    async def recording_state(
        self,
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Inspect current trajectory/video recording status (`get_recording_state`)."""
        return await _tool("get_recording_state", {}, timeout)

    def render(
        self, observation: Mapping[str, object], *, max_chars: int = 8000
    ) -> str:
        """Render an observation's accessibility elements as bounded text."""
        return render(observation, max_chars=max_chars)

    def find(
        self,
        observation: Mapping[str, object],
        **query: Unpack[ElementQuery],
    ) -> list[Record]:
        """Find matching accessibility elements in a window observation."""
        return find(observation, **query)

    def one(
        self,
        observation: Mapping[str, object],
        **query: Unpack[ElementQuery],
    ) -> Record:
        """Require exactly one matching accessibility element in a window
        observation."""
        return one(observation, **query)

    async def click(
        self,
        target: object,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        button: str | None = None,
        count: int | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Click an `element_token` (or element record) or `(x, y)` on `target`."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "delivery_mode": default_delivery(spec, delivery_mode),
        }
        args.update(_point("click", element_or_x, y, element_token))
        args.update(_given(button=button, count=_opt(int, count)))
        return await _tool("click", args, timeout)

    async def _secondary_click(
        self,
        tool: str,
        target: object,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        spec = target_spec(target)
        if spec.get("kind") == "desktop":
            return await self.click(
                target,
                element_or_x,
                y,
                element_token=element_token,
                button="right" if tool == "right_click" else None,
                count=2 if tool == "double_click" else None,
                delivery_mode=delivery_mode,
                timeout=timeout,
                **options,
            )
        args: dict[str, object] = {
            **options,
            "pid": spec["pid"],
            "delivery_mode": default_delivery(spec, delivery_mode),
        }
        wid = spec["window_id"]
        args.update(_point(tool, element_or_x, y, element_token, window_id=wid))
        return await _tool(tool, args, timeout)

    async def double_click(
        self,
        target: object,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Double-click an element or `(x, y)` on `target` (`double_click`)."""
        return await self._secondary_click(
            "double_click",
            target,
            element_or_x,
            y,
            element_token=element_token,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def right_click(
        self,
        target: object,
        element_or_x: object = None,
        y: float | None = None,
        *,
        element_token: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Right-click an element or `(x, y)` on `target` (`right_click`)."""
        return await self._secondary_click(
            "right_click",
            target,
            element_or_x,
            y,
            element_token=element_token,
            delivery_mode=delivery_mode,
            timeout=timeout,
            **options,
        )

    async def move(
        self,
        target: object,
        x: float,
        y: float,
        *,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Move the agent cursor to `(x, y)` on `target` (`move_cursor`)."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "x": float(x),
            "y": float(y),
        }
        return await _tool("move_cursor", args, timeout)

    async def drag(
        self,
        target: object,
        from_x: float,
        from_y: float,
        to_x: float,
        to_y: float,
        *,
        delivery_mode: str | None = None,
        duration_ms: int | None = None,
        steps: int | None = None,
        button: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Drag from `(from_x, from_y)` to `(to_x, to_y)` on `target` (`drag`)."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "from_x": float(from_x),
            "from_y": float(from_y),
            "to_x": float(to_x),
            "to_y": float(to_y),
            **_given(
                delivery_mode=_mode(spec, delivery_mode),
                duration_ms=_opt(int, duration_ms),
                steps=_opt(int, steps),
                button=button,
            ),
        }
        return await _tool("drag", args, timeout)

    async def scroll(
        self,
        target: object,
        x: float,
        y: float,
        direction: str = "down",
        *,
        amount: int | None = None,
        by: str | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Scroll `up`, `down`, `left`, or `right` at `(x, y)` on `target`
        (`scroll`)."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "x": float(x),
            "y": float(y),
            "direction": direction,
            **_given(
                amount=_opt(int, amount),
                by=by,
                delivery_mode=_mode(spec, delivery_mode),
            ),
        }
        return await _tool("scroll", args, timeout)

    async def type_text(
        self,
        target: object,
        text: str,
        *,
        element: object = None,
        element_token: str | None = None,
        x: float | None = None,
        y: float | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Insert `text` into `target` (optionally addressing `element` or `(x, y)`)."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "text": str(text),
            **_given(element_token=element_token or extract_element_token(element)),
        }
        if x is not None and y is not None:
            args["x"] = float(x)
            args["y"] = float(y)
        args.update(_given(delivery_mode=_mode(spec, delivery_mode)))
        return await _tool("type_text", args, timeout)

    async def set_value(
        self,
        target: object,
        value: str,
        *,
        element: object = None,
        element_token: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Set a native control's value by `element_token` (`set_value`)."""
        args: dict[str, object] = {
            **options,
            "value": str(value),
        }
        token = (
            element_token
            or extract_element_token(element)
            or extract_element_token(target)
        )
        if token is not None:
            args["element_token"] = token
            if (
                isinstance(target, dict)
                and isinstance(target.get("pid"), int)
                and target["pid"] > 0
            ):
                args["pid"] = int(target["pid"])
        else:
            raise ValueError(
                "set_value requires an element record or element_token= "
                "from cua.observe()"
            )
        return await _tool("set_value", args, timeout)

    async def press_key(
        self,
        target: object,
        key: str,
        *,
        modifiers: list[str] | None = None,
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Send one key press to `target` (`press_key`)."""
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "key": str(key),
            **_given(
                modifiers=_opt(_strings, modifiers),
                delivery_mode=_mode(spec, delivery_mode),
            ),
        }
        return await _tool("press_key", args, timeout)

    async def hotkey(
        self,
        target: object,
        *keys: str | list[str] | tuple[str, ...],
        delivery_mode: str | None = None,
        timeout: float = CALL_TIMEOUT,
        **options: object,
    ) -> Record:
        """Send a multi-key chord (at least 2 keys, e.g. `'cmd', 's'`) to
        `target` (`hotkey`)."""
        flat = _flat(keys)
        if len(flat) < 2:
            raise ValueError("hotkey requires at least two keys")
        spec = target_spec(target)
        args: dict[str, object] = {
            **options,
            "target": spec,
            "keys": flat,
            **_given(delivery_mode=_mode(spec, delivery_mode)),
        }
        return await _tool("hotkey", args, timeout)

    async def menu(
        self,
        target: object,
        *path: str | list[str] | tuple[str, ...],
        window_id: int | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Invoke an application menu path such as `'File', 'Save'` (`invoke_menu`)."""
        pid, wid = window_ids(target, window_id)
        flat = _flat(path)
        if not flat:
            raise ValueError("menu requires at least one menu label")
        args = {"pid": pid, "window_id": wid, "path": flat}
        return await _tool("invoke_menu", args, timeout)

    async def frame(
        self,
        target: object,
        x: float,
        y: float,
        width: float,
        height: float,
        *,
        window_id: int | None = None,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Set a top-level window's geometry (`set_window_frame`)."""
        pid, wid = window_ids(target, window_id)
        args = {
            "pid": pid,
            "window_id": wid,
            "x": float(x),
            "y": float(y),
            "width": float(width),
            "height": float(height),
        }
        return await _tool("set_window_frame", args, timeout)

    async def verify(
        self,
        target: object,
        expect: Sequence[Mapping[str, object]] | Mapping[str, object],
        *,
        window_id: int | None = None,
        timeout_ms: int | None = None,
        stable_samples: int | None = None,
        include_screenshot: bool = False,
        timeout: float = CALL_TIMEOUT,
    ) -> Record:
        """Check 1..8 postcondition predicates against a window (`verify_state`)."""
        pid, wid = window_ids(target, window_id)
        predicates = [expect] if isinstance(expect, Mapping) else list(expect)
        if not predicates:
            raise ValueError("verify requires at least one predicate in expect")
        args: dict[str, object] = {
            "pid": pid,
            "window_id": wid,
            "expect": predicates,
            "include_screenshot": bool(include_screenshot),
            **_given(
                timeout_ms=_opt(int, timeout_ms),
                stable_samples=_opt(int, stable_samples),
            ),
        }
        envelope, result = await CLIENT.call_tool("verify_state", args, timeout=timeout)
        if include_screenshot:
            attach_from_result(envelope)
        return result

    async def close(self) -> None:
        """End the active `cua-driver` session and close its stdio process."""
        await CLIENT.close()

    @override
    def __repr__(self) -> str:
        return (
            "<cua api: apps(), windows(), window(), launch(), observe(), desktop(), "
            "zoom(), focus(), kill(), clipboard(), permissions(), health(), "
            "start_recording(), stop_recording(), recording_state(), "
            "render(), find(), one(), click(), double_click(), right_click(), "
            "move(), drag(), scroll(), type_text(), set_value(), press_key(), "
            "hotkey(), menu(), frame(), verify(), tools(), call(), "
            "configure(), close(), spaces>"
        )


cua = Cua()
sys.modules["cua"] = sys.modules[_PACKAGE]


async def _cleanup() -> None:
    await CLIENT.close()
    spaces = sys.modules.get("albedo_plugins.cua_spaces")
    if spaces is not None:
        await spaces.close_all()


def setup(api: PythonApi) -> dict[str, object]:
    STATE.settings_call = api.host_now
    STATE.attach_media = api.attach_media
    api.on_shutdown(_cleanup)
    if api.owns_resources is not None:
        api.owns_resources(CLIENT.is_running)
    return {"cua": cua, "CuaError": CuaError}

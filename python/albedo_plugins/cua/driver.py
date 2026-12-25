"""Persistent cua-driver MCP subprocess, config, targets, and media handling."""

import asyncio
import base64
import binascii
import contextlib
import json
import os
import sys
import warnings
from collections.abc import Mapping
from pathlib import Path
lazy import shutil
lazy import uuid

import albedo_helper_lifetime
import albedo_hook as hook
import albedo_trace
from albedo_api import Record, check_timeout
from albedo_api import nested_record as _record
from albedo_plugins.cua.observation import as_record
from albedo_plugins.cua_context import STATE, CuaError, settings_section

STARTUP_TIMEOUT = 15.0
CALL_TIMEOUT = 60.0
STDERR_TAIL = 8192
STREAM_LIMIT = 16 * 1024 * 1024  # 16 MiB per JSON-RPC line


configured: dict[str, str | None] = {}


def _settings() -> dict[str, str]:
    """The driver's executable and socket; a blank one raises CuaError."""
    section = settings_section()
    result: dict[str, str] = {}
    for key in ("executable", "socket"):
        if key not in section:
            continue
        value = section[key]
        if not isinstance(value, str) or not value.strip():
            raise CuaError(
                f"cua.{key} must be a non-empty string", code="invalid_settings"
            )
        result[key] = value.strip()
    return result


def _candidate_paths() -> list[Path]:
    home = Path.home()
    candidates = [
        home / ".local" / "bin" / "cua-driver",
        Path("/Applications/CuaDriver.app/Contents/MacOS/cua-driver"),
        home / "Applications" / "CuaDriver.app/Contents/MacOS/cua-driver",
    ]
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        candidates.append(
            Path(local_app_data)
            / "Programs"
            / "Cua"
            / "cua-driver"
            / "bin"
            / "cua-driver.exe"
        )
    return candidates


def _macos_needs_direct(socket: str | None) -> bool:
    """When macOS has neither CuaDriver.app nor a running daemon socket, a standalone
    cua-driver binary must run with `mcp --direct` instead of `open -a CuaDriver`."""
    if sys.platform != "darwin" or socket is not None:
        return False
    home = Path.home()
    for bundle in (
        Path("/Applications/CuaDriver.app"),
        home / "Applications" / "CuaDriver.app",
    ):
        if bundle.exists():
            return False
    for sock in (
        home / "Library" / "Caches" / "cua-driver" / "cua-driver.sock",
        home / "Library" / "Caches" / "cua-driver-local" / "cua-driver.sock",
    ):
        if sock.exists():
            return False
    return True


def _expand_optional_path(raw: str | None) -> str | None:
    if not raw:
        return None
    stripped = raw.strip()
    if not stripped:
        return None
    return str(Path(stripped).expanduser()) if stripped.startswith("~") else stripped


def _find_explicit_executable(expanded: str) -> str:
    found = shutil.which(expanded)
    if not found and Path(expanded).is_file() and os.access(expanded, os.X_OK):
        found = str(Path(expanded).resolve())
    if found:
        return found
    raise CuaError(
        f"cua-driver executable was not found or is not executable: {expanded}",
        code="executable_not_found",
        executable=expanded,
        recovery=(
            'Pass cua.configure(executable="/path/to/cua-driver"), set '
            "$ALBEDO_CUA_DRIVER, or install cua-driver onto PATH."
        ),
    )


def _find_default_executable() -> str:
    found = shutil.which("cua-driver")
    if found:
        return found
    for path in _candidate_paths():
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    raise CuaError(
        "cua-driver was not found on PATH or in standard install locations.",
        code="executable_not_found",
        recovery=(
            'Install cua-driver, set $ALBEDO_CUA_DRIVER or the "cua" section '
            "of extensions.json, or call "
            'cua.configure(executable="/path/to/cua-driver").'
        ),
    )


def resolve_config(
    executable: str | os.PathLike[str] | None = None,
    socket: str | os.PathLike[str] | None = None,
) -> tuple[str, str | None]:
    settings = _settings()
    raw_exec = (
        os.fspath(executable)
        if executable is not None
        else configured.get("executable")
        or os.environ.get("ALBEDO_CUA_DRIVER")
        or os.environ.get("CUA_DRIVER_PATH")
        or settings.get("executable")
    )
    raw_socket = (
        os.fspath(socket)
        if socket is not None
        else configured.get("socket")
        or os.environ.get("ALBEDO_CUA_SOCKET")
        or settings.get("socket")
    )
    resolved_socket = _expand_optional_path(raw_socket)
    expanded_exec = _expand_optional_path(raw_exec)
    resolved_exec = (
        _find_explicit_executable(expanded_exec)
        if expanded_exec is not None
        else _find_default_executable()
    )
    return resolved_exec, resolved_socket


def _target_spec_str(target: str, window_id: int | None) -> dict[str, object]:
    if target in ("desktop", "primary"):
        if window_id is not None:
            raise ValueError("desktop target cannot be combined with window_id")
        return {"kind": "desktop", "display_id": "primary"}
    if target.startswith("desktop:"):
        if window_id is not None:
            raise ValueError("desktop target cannot be combined with window_id")
        display = target.partition(":")[2].strip() or "primary"
        return {"kind": "desktop", "display_id": display}
    raise ValueError(
        f"invalid target string {target!r}; use 'desktop', "
        "a (pid, window_id) pair, or a window/snapshot record"
    )


def _target_spec_dict(
    target: dict[object, object], window_id: int | None
) -> dict[str, object]:
    if target.get("kind") == "desktop" or target.get("scope") == "desktop":
        if window_id is not None:
            raise ValueError("desktop target cannot be combined with window_id")
        return {
            "kind": "desktop",
            "display_id": str(target.get("display_id") or "primary"),
        }
    pid = target.get("pid")
    wid = window_id if window_id is not None else target.get("window_id")
    windows = target.get("windows")
    if wid is None and isinstance(windows, list) and len(windows) == 1:
        first = windows[0]
        if isinstance(first, dict):
            wid = first.get("window_id")
    if isinstance(pid, int) and pid > 0 and isinstance(wid, int) and wid > 0:
        return {"kind": "window", "pid": int(pid), "window_id": int(wid)}
    raise ValueError(
        "target dict must carry positive pid and window_id (or kind='desktop')"
    )


def target_spec(
    target: object,
    window_id: int | None = None,
) -> dict[str, object]:
    """Normalize a target into cua-driver's tagged `{kind, ...}` union."""
    if isinstance(target, str):
        return _target_spec_str(target, window_id)
    if isinstance(target, (tuple, list)) and len(target) == 2:
        if window_id is not None:
            raise ValueError("target tuple already includes window_id")
        pid_val, wid_val = int(target[0]), int(target[1])
        if pid_val <= 0 or wid_val <= 0:
            raise ValueError("window target requires positive pid and window_id")
        return {"kind": "window", "pid": pid_val, "window_id": wid_val}
    if isinstance(target, dict):
        return _target_spec_dict(target, window_id)
    if isinstance(target, int) and not isinstance(target, bool):
        if (
            window_id is None
            or isinstance(window_id, bool)
            or int(window_id) <= 0
            or target <= 0
        ):
            raise ValueError(
                "an integer pid target requires a positive window_id argument"
            )
        return {"kind": "window", "pid": int(target), "window_id": int(window_id)}
    raise TypeError(
        f"unsupported target {target!r}; pass a window/observation record, "
        "(pid, window_id), or 'desktop'"
    )


def window_ids(target: object, window_id: int | None = None) -> tuple[int, int]:
    """Extract exact `(pid, window_id)` for window-only tools."""
    spec = target_spec(target, window_id)
    if spec.get("kind") != "window":
        raise ValueError(
            "this operation requires a window target (pid and window_id), not desktop"
        )
    pid, wid = spec["pid"], spec["window_id"]
    assert isinstance(pid, int) and isinstance(wid, int)
    return pid, wid


def _optional_positive_wid(wid: object) -> int | None:
    if wid is None:
        return None
    if not isinstance(wid, (int, str)):
        raise TypeError("window_id must be a positive integer")
    value = int(wid)
    if isinstance(wid, bool) or value <= 0:
        raise ValueError("window_id must be a positive integer")
    return value


def _pid_and_wid_from_dict(
    target: dict[object, object], window_id: int | None
) -> tuple[int, int | None]:
    pid = target.get("pid")
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        raise ValueError("target dict must carry a positive pid")
    wid = window_id if window_id is not None else target.get("window_id")
    windows = target.get("windows")
    if wid is None and isinstance(windows, list) and len(windows) == 1:
        first = windows[0]
        if isinstance(first, dict):
            wid = first.get("window_id")
    return int(pid), _optional_positive_wid(wid)


def pid_and_optional_wid(
    target: object, window_id: int | None = None
) -> tuple[int, int | None]:
    """Extract `pid` and optional `window_id` from a pid, window, app, or snapshot."""
    if isinstance(target, (tuple, list)) and len(target) == 2:
        if window_id is not None:
            raise ValueError("target tuple already includes window_id")
        pid_val, wid_val = int(target[0]), int(target[1])
        if pid_val <= 0 or wid_val <= 0:
            raise ValueError("window target requires positive pid and window_id")
        return pid_val, wid_val
    if isinstance(target, dict):
        return _pid_and_wid_from_dict(target, window_id)
    if isinstance(target, int) and not isinstance(target, bool) and target > 0:
        return int(target), _optional_positive_wid(window_id)
    raise ValueError("target must be a positive pid or a record with a positive pid")


def extract_element_token(value: object) -> str | None:
    if isinstance(value, str) and value.strip():
        return value.strip()
    if isinstance(value, dict):
        token = value.get("element_token") or value.get("ref")
        if isinstance(token, str) and token.strip():
            return token.strip()
    return None


def default_delivery(
    target_spec: Mapping[str, object], delivery_mode: str | None
) -> str:
    if delivery_mode is not None:
        if delivery_mode not in ("background", "foreground"):
            raise ValueError("delivery_mode must be 'background' or 'foreground'")
        return delivery_mode
    return "foreground" if target_spec.get("kind") == "desktop" else "background"


def _nonempty_str(mapping: Mapping[str, object], key: str) -> str | None:
    value = mapping.get(key)
    return value if isinstance(value, str) and value else None


def _extract_content_texts(result: Mapping[str, object], *, strip: bool) -> list[str]:
    content = result.get("content")
    if not isinstance(content, list):
        return []
    texts: list[str] = []
    for item in content:
        if not isinstance(item, dict) or item.get("type") != "text":
            continue
        text = item.get("text")
        if not isinstance(text, str):
            continue
        value = text.strip() if strip else text
        if value:
            texts.append(value)
    return texts


def _extract_error(tool: str, result: Mapping[str, object]) -> CuaError:
    structured = result.get("structuredContent")
    details: dict[str, object] = (
        dict(structured) if isinstance(structured, dict) else {}
    )
    refusal = details.get("refusal")
    refusal_map: Mapping[str, object] = refusal if isinstance(refusal, dict) else {}
    code = (
        _nonempty_str(refusal_map, "code")
        or _nonempty_str(details, "code")
        or "tool_error"
    )
    message = _nonempty_str(refusal_map, "message") or ""
    if not message:
        texts = _extract_content_texts(result, strip=True)
        message = "\n".join(texts) if texts else f"cua-driver {tool} failed"
    details.pop("code", None)
    details.pop("message", None)
    return CuaError(message, code=code, tool=tool, **details)


def _decode_b64_bytes(value: object) -> bytes | None:
    if not isinstance(value, str) or not value:
        return None
    with contextlib.suppress(binascii.Error, ValueError):
        return base64.b64decode(value)
    return None


def _decode_content_screenshot(result: Mapping[str, object]) -> bytes | None:
    content = result.get("content")
    if not isinstance(content, list):
        return None
    for item in content:
        if not isinstance(item, dict) or item.get("type") != "image":
            continue
        b64 = item.get("data")
        if isinstance(b64, str) and b64:
            return _decode_b64_bytes(b64)
    return None


def attach_from_result(
    result: Mapping[str, object], out_file: Path | None = None
) -> bytes | None:
    """Read PNG/JPEG bytes from `out_file` or inline MCP image content and
    attach to the cell."""
    raw: bytes | None = None
    with albedo_trace.unobserved():
        if out_file is not None and out_file.is_file():
            with contextlib.suppress(OSError):
                data = out_file.read_bytes()
                if data:
                    raw = data
    if raw is None:
        raw = _decode_content_screenshot(result)
    if raw is None:
        structured = result.get("structuredContent")
        if isinstance(structured, dict):
            raw = _decode_b64_bytes(structured.get("screenshot_png_b64"))
    if raw and STATE.attach_media is not None:
        try:
            STATE.attach_media(raw)
        except Exception as error:  # noqa: BLE001 -- media attachment failure warns without losing screenshot bytes
            warnings.warn(f"screenshot not attached: {error}", stacklevel=2)
    return raw


def resolve_path(path: str | os.PathLike[str]) -> str:
    return str(Path(path).expanduser().resolve())


def prepare_screenshot_path(
    screenshot_out_file: str | os.PathLike[str] | None,
    scratch_dir: str,
    default_name: str,
    *,
    create_parent: bool,
) -> Path:
    path = (
        Path(screenshot_out_file).expanduser().resolve()
        if screenshot_out_file is not None
        else Path(scratch_dir) / default_name
    )
    if create_parent:
        path.parent.mkdir(parents=True, exist_ok=True)
    return path


class DriverClient:
    """One persistent `cua-driver mcp` stdio session owned by this kernel."""

    def __init__(self) -> None:
        self._process: asyncio.subprocess.Process | None = None
        self._driver_control: int | None = None
        self._executable: str | None = None
        self._socket: str | None = None
        self._lock = asyncio.Lock()
        self._next_id = 0
        self._stderr_tail = bytearray()
        self._stderr_task: asyncio.Task[None] | None = None
        self._session_name = ""

    def is_running(self) -> bool:
        return self._process is not None and self._process.returncode is None

    async def _drain_stderr(self, stream: asyncio.StreamReader) -> None:
        with contextlib.suppress(OSError):
            while chunk := await stream.read(4096):
                self._stderr_tail.extend(chunk)
                del self._stderr_tail[:-STDERR_TAIL]

    def _stderr_text(self) -> str:
        return bytes(self._stderr_tail).decode("utf-8", errors="replace").strip()

    async def _ensure_started(self, timeout: float) -> None:
        executable, socket = resolve_config()
        if (
            self.is_running()
            and self._executable == executable
            and self._socket == socket
        ):
            return
        await self._stop_process()
        self._session_name = f"albedo-{uuid.uuid4().hex[:8]}"
        argv = [executable, "mcp"]
        if socket is not None:
            argv.extend(["--socket", socket])
        elif _macos_needs_direct(socket):
            argv.append("--direct")
        env = os.environ.copy()
        env.setdefault("DO_NOT_TRACK", "1")
        env.setdefault("CUA_TELEMETRY", "0")
        self._stderr_tail.clear()
        reading, writing = os.pipe()
        try:
            with albedo_trace.unobserved():
                process = await asyncio.create_subprocess_exec(
                    sys.executable,
                    albedo_helper_lifetime.__file__,
                    str(reading),
                    *argv,
                    pass_fds=(reading,),
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    env=env,
                    limit=STREAM_LIMIT,
                )
        except OSError as error:
            os.close(writing)
            raise CuaError(
                f"failed to start cua-driver ({executable}): {error}",
                code="launch_failed",
                executable=executable,
            ) from error
        except BaseException:
            os.close(writing)
            raise
        finally:
            os.close(reading)
        self._driver_control = writing
        self._process = process
        self._executable = executable
        self._socket = socket
        if process.stderr is not None:
            with albedo_trace.unobserved():
                self._stderr_task = asyncio.create_task(
                    self._drain_stderr(process.stderr)
                )
        try:
            await self._rpc(
                "initialize",
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "albedo", "version": "1.0.0"},
                },
                timeout=min(timeout, STARTUP_TIMEOUT),
            )
        except BaseException:
            await self._stop_process()
            raise

    @staticmethod
    def _parse_rpc_response(text: str, request_id: int) -> dict[str, object] | None:
        try:
            message = json.loads(text)
        except json.JSONDecodeError as error:
            raise CuaError(
                f"cua-driver returned invalid JSON: {text[:200]}",
                code="protocol_error",
            ) from error
        if not isinstance(message, dict) or message.get("id") != request_id:
            return None
        if "error" in message and message["error"] is not None:
            err = message["error"]
            msg = err.get("message", str(err)) if isinstance(err, dict) else str(err)
            raise CuaError(
                str(msg),
                code="rpc_error",
                rpc_code=err.get("code") if isinstance(err, dict) else None,
            )
        result = message.get("result")
        return result if isinstance(result, dict) else {"value": result}

    async def _write_and_read_rpc(
        self, request_id: int, line: bytes, limit: float
    ) -> dict[str, object]:
        assert self._process is not None
        assert self._process.stdin is not None
        assert self._process.stdout is not None
        self._process.stdin.write(line)
        await asyncio.wait_for(self._process.stdin.drain(), timeout=limit)
        while True:
            raw_line = await asyncio.wait_for(
                self._process.stdout.readline(), timeout=limit
            )
            if not raw_line:
                stderr = self._stderr_text()
                raise CuaError(
                    "cua-driver exited unexpectedly"
                    + (f": {stderr}" if stderr else ""),
                    code="connection_lost",
                    executable=self._executable,
                    stderr_tail=stderr,
                )
            text = raw_line.decode("utf-8", errors="replace").strip()
            if not text:
                continue
            response = self._parse_rpc_response(text, request_id)
            if response is not None:
                return response

    async def _rpc(
        self,
        method: str,
        params: Mapping[str, object],
        *,
        timeout: float,
    ) -> dict[str, object]:
        self._next_id += 1
        request_id = self._next_id
        line = (
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": params,
                },
                separators=(",", ":"),
            ).encode("utf-8")
            + b"\n"
        )
        try:
            return await self._write_and_read_rpc(request_id, line, timeout)
        except TimeoutError:
            await self._stop_process()
            raise CuaError(
                f"cua-driver {method} timed out after {timeout:g}s",
                code="timeout",
            ) from None

    async def request(
        self,
        method: str,
        params: Mapping[str, object],
        *,
        timeout: float = CALL_TIMEOUT,
    ) -> dict[str, object]:
        check_timeout(timeout)
        async with self._lock:
            await self._ensure_started(timeout)
            return await self._rpc(method, params, timeout=timeout)

    @staticmethod
    def _envelope_to_record(envelope: Mapping[str, object]) -> Record:
        structured = envelope.get("structuredContent")
        if isinstance(structured, dict):
            payload = dict(structured)
            payload.pop("screenshot_png_b64", None)
            return as_record(payload)
        text = "\n".join(_extract_content_texts(envelope, strip=False))
        if not text:
            return Record({})
        try:
            parsed = json.loads(text)
        except json.JSONDecodeError:
            return Record({"text": text})
        if isinstance(parsed, dict):
            return as_record(parsed)
        return Record({"text": text, "value": _record(parsed)})

    async def call_tool(
        self,
        tool: str,
        arguments: Mapping[str, object] | None = None,
        *,
        timeout: float = CALL_TIMEOUT,
        session_scoped: bool = True,
    ) -> tuple[dict[str, object], Record]:
        args = dict(arguments or {})

        async def call(given: dict[str, object]) -> dict[str, object]:
            check_timeout(timeout)
            async with self._lock:
                await self._ensure_started(timeout)
                # Starting or replacing the driver creates a new session name.
                arguments = dict(given)
                if session_scoped:
                    arguments.setdefault("session", self._session_name)
                return await self._rpc(
                    "tools/call",
                    {"name": tool, "arguments": arguments},
                    timeout=timeout,
                )

        envelope = await albedo_trace.noted(
            "cua",
            tool,
            hook.around("cua." + tool, args, call),
            lambda envelope: (envelope.get("isError") is not True, ""),
            json.dumps(args, default=str)[:512],
        )
        if envelope.get("isError") is True:
            raise _extract_error(tool, envelope)
        return envelope, self._envelope_to_record(envelope)

    async def _stop_process(self) -> None:
        process, self._process = self._process, None
        stderr_task, self._stderr_task = self._stderr_task, None
        control, self._driver_control = self._driver_control, None
        if control is not None:
            os.close(control)
        if process is not None:
            if process.stdin is not None:
                with contextlib.suppress(OSError):
                    process.stdin.close()
            if process.returncode is None:
                try:
                    await asyncio.wait_for(process.wait(), timeout=5.0)
                except TimeoutError:
                    with contextlib.suppress(ProcessLookupError, OSError):
                        process.kill()
                    with contextlib.suppress(TimeoutError, OSError):
                        await asyncio.wait_for(process.wait(), timeout=1.0)
        if stderr_task is not None:
            stderr_task.cancel()
            await asyncio.wait({stderr_task})

    async def close(self) -> None:
        async with self._lock:
            if self.is_running():
                with contextlib.suppress(
                    CuaError, OSError, RuntimeError, TimeoutError, ValueError
                ):
                    await self._rpc(
                        "tools/call",
                        {
                            "name": "end_session",
                            "arguments": {"session": self._session_name},
                        },
                        timeout=2.0,
                    )
            await self._stop_process()


CLIENT = DriverClient()

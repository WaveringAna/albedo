"""Explicit Chrome process ownership; no CLI, driver, or second event loop."""

import asyncio
import atexit
import contextlib
import io
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from collections.abc import Sequence
from pathlib import Path
from typing import BinaryIO

import albedo_proc
from albedo_plugins.browser import hooks, paths
from albedo_plugins.browser.cleanup import finish_cleanup
from albedo_plugins.browser.errors import LaunchError
from albedo_plugins.browser.transport import DEFAULT_MAX_MESSAGE_BYTES, positive
lazy from albedo_plugins.browser.session import Browser, connect

_MARKER = ".albedo-browser-profile"
_LOCK = ".albedo-browser-launch.lock"
# One strong reference per live owned process, including deliberately disconnected ones.
# A normal interpreter exit gets a best-effort cleanup. SIGKILL cannot run atexit.
_LIVE: set[OwnedChrome] = set()
# How long a spawned browser nobody uses stays open (session.close_when_idle).
IDLE_SECONDS = 300


def _platform_chrome_candidates() -> list[Path]:
    candidates: list[Path] = []
    for root in (Path("/Applications"), Path.home() / "Applications"):
        for app, binary in (
            ("Google Chrome", "Google Chrome"),
            ("Chromium", "Chromium"),
            ("Google Chrome for Testing", "Google Chrome for Testing"),
        ):
            candidates.append(root / f"{app}.app/Contents/MacOS" / binary)
    for variable in ("PROGRAMFILES", "PROGRAMFILES(X86)", "LOCALAPPDATA"):
        root_dir = os.environ.get(variable)
        if root_dir:
            candidates.extend(
                (
                    Path(root_dir) / "Google/Chrome/Application/chrome.exe",
                    Path(root_dir) / "Chromium/Application/chrome.exe",
                )
            )
    return candidates


def _resolve_explicit_executable(explicit: str | os.PathLike[str]) -> str:
    raw = os.fspath(explicit)
    candidate = str(Path(raw).expanduser()) if raw.startswith("~") else raw
    found = shutil.which(candidate)
    if found:
        return found
    raise LaunchError(
        "Chrome executable was not found or is not executable.",
        reason="executable_not_found",
        executable=candidate,
        recovery=(
            'Pass executable="/path/to/chrome" or install Chrome/Chromium '
            "in the kernel environment."
        ),
    )


def _find_headless_shell() -> str | None:
    home = paths.home()
    # Full Chrome's headless launches still leave macOS recent-app Dock tiles.
    for candidate in (
        "chrome-headless-shell",
        str(home / "browsers/chrome-headless-shell"),
    ):
        if found := shutil.which(candidate):
            # The shell locates ICU and other resources beside its executable.
            return str(Path(found).resolve())
    return None


def _find_installed_chrome() -> str | None:
    for name in (
        "chromium",
        "chromium-browser",
        "google-chrome",
        "google-chrome-stable",
        "chrome",
    ):
        if found := shutil.which(name):
            return found
    for path in _platform_chrome_candidates():
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return None


def _executable(requested: str | os.PathLike[str] | None, *, headless: bool) -> str:
    explicit = (
        requested
        or os.environ.get("ALBEDO_BROWSER_EXECUTABLE")
        or os.environ.get("PRIME_BROWSER_EXECUTABLE")
        or os.environ.get("CHROME_PATH")
    )
    if explicit:
        return _resolve_explicit_executable(explicit)
    if headless and (shell := _find_headless_shell()):
        return shell
    if installed := _find_installed_chrome():
        return installed
    raise LaunchError(
        "Chrome/Chromium was not found. spawn() does not download a browser.",
        reason="executable_not_found",
        recovery='Install Chrome/Chromium, or pass executable="/path/to/chrome".',
    )


def _extra_args(args: Sequence[str]) -> list[str]:
    if isinstance(args, (str, bytes)):
        raise TypeError(
            "args must be a sequence of separate --flag strings, not a shell command"
        )
    reserved = {
        "--user-data-dir",
        "--profile-directory",
        "--headless",
        "--no-sandbox",
        "--disable-setuid-sandbox",
    }
    result = []
    for arg in args:
        if (
            not isinstance(arg, str)
            or not arg.startswith("--")
            or arg == "--"
            or "\x00" in arg
        ):
            raise ValueError(
                "Each extra argument must be a separate --flag string; "
                "no positional URLs"
            )
        key = arg.split("=", 1)[0]
        if key in reserved or key.startswith("--remote-debugging"):
            raise ValueError(
                f"{key} is managed by spawn(); use its named options instead"
            )
        result.append(arg)
    return result


def _command(
    executable: str,
    profile: Path,
    *,
    headless: bool,
    sandbox: bool,
    args: Sequence[str],
) -> list[str]:
    """The exact argv for one owned Chrome, kept apart so tests can read it."""
    command = [
        executable,
        f"--user-data-dir={profile}",
        "--remote-debugging-address=127.0.0.1",
        "--remote-debugging-port=0",
        "--no-first-run",
        "--no-default-browser-check",
    ]
    if sys.platform == "darwin":
        # Otherwise Chrome resolves no default keychain for its own process and
        # puts up a blocking "Keychain Not Found" panel before it can store its
        # cookie key. A profile albedo owns has no business in the keychain.
        command.append("--use-mock-keychain")
    elif sys.platform == "linux":
        # Otherwise Chrome asks the desktop's keyring for its cookie key, and
        # while a locked keyring waits for its password no page loads.
        command.append("--password-store=basic")
    if headless:
        command.extend(["--headless=new", "--disable-dev-shm-usage"])
    if not sandbox:
        command.append("--no-sandbox")
    command.extend(args)
    command.append("about:blank")
    return command


class OwnedChrome:
    """Internal lifecycle object; Browser delegates to it only after successful
    spawn."""

    def __init__(self, profile: str | os.PathLike[str] | None) -> None:
        self.temporary = profile is None
        self.profile = (
            Path(tempfile.mkdtemp(prefix="prime-browser-"))
            if profile is None
            else Path(profile).expanduser().resolve()
        )
        self.process: subprocess.Popen[bytes] | None = None
        self.log: BinaryIO | None = None
        self._resources = contextlib.ExitStack()
        self._lock_fd: int | None = None
        # The watchdog, and the write end of its pipe (watchdog.py).
        self._watchdog: subprocess.Popen[bytes] | None = None
        self._watchdog_fd: int | None = None
        self._released = False
        try:
            self._acquire_profile()
        except BaseException:
            self._release()
            raise

    def _acquire_profile(self) -> None:
        # The profile's lock and marker are the browser's bookkeeping, not the
        # cell's work, so they stay out of its file-change trace.
        with hooks.unobserved():
            self.profile.mkdir(parents=True, exist_ok=True, mode=0o700)
            # O_EXCL closes the race between two spawn() calls using the
            # same profile.
            try:
                self._lock_fd = os.open(
                    self.profile / _LOCK,
                    os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                    0o600,
                )
                os.write(self._lock_fd, f"kernel_pid={os.getpid()}\n".encode())
            except FileExistsError as exc:
                raise LaunchError(
                    "This profile is already reserved by another spawn().",
                    reason="profile_in_use",
                    profile=str(self.profile),
                    recovery=(
                        "Use a different profile, or close its owning Browser. "
                        "Do not delete a live lock."
                    ),
                ) from exc
            marker = self.profile / _MARKER
            if not marker.is_file() and any(
                p.name != _LOCK for p in self.profile.iterdir()
            ):
                raise LaunchError(
                    "Refusing a nonempty profile not created for this skill.",
                    reason="unsafe_profile",
                    profile=str(self.profile),
                    recovery=(
                        "Use a new empty directory, not your normal browser profile."
                    ),
                )
            # lexists notices dangling singleton symlinks too: don't guess whether a
            # previous Chrome crashed, or attach to somebody else's running process.
            if any(
                os.path.lexists(self.profile / name)
                for name in ("SingletonLock", "SingletonSocket")
            ):
                raise LaunchError(
                    "Chrome has a singleton lock in this profile.",
                    reason="profile_in_use",
                    profile=str(self.profile),
                )
            marker.touch(mode=0o600, exist_ok=True)
            # After acquiring our exclusive lock, remove only stale
            # discovery metadata.
            (self.profile / "DevToolsActivePort").unlink(missing_ok=True)
            fd, log_path = tempfile.mkstemp(prefix="prime-browser-log-")
            with contextlib.suppress(OSError):
                Path(log_path).unlink()
            self.log = self._resources.enter_context(io.FileIO(fd, "w+b"))

    def start(
        self, executable: str, *, headless: bool, sandbox: bool, args: list[str]
    ) -> None:
        command = _command(
            executable, self.profile, headless=headless, sandbox=sandbox, args=args
        )
        # Intentionally no await between process creation and taking ownership. A
        # cancelled create_subprocess_exec() can otherwise lose its returned handle.
        # Output goes to a temporary file: no pipe backpressure or kernel-stdout noise.
        self.process = subprocess.Popen(  # noqa: S603 -- vetted browser argv list
            command,
            stdin=subprocess.DEVNULL,
            stdout=self.log,
            stderr=self.log,
            start_new_session=(os.name == "posix"),
        )
        _LIVE.add(self)
        if os.name == "posix":
            self._watch()

    def _watch(self) -> None:
        """Starts the watchdog that ends Chrome if this kernel dies without
        closing it. Without one, Chrome is still closed on a normal exit."""
        assert self.process is not None
        reading, writing = os.pipe()
        try:
            self._watchdog = subprocess.Popen(  # noqa: S603 -- vetted watchdog argv list
                [
                    albedo_proc.named_python("watchdog"),
                    str(Path(__file__).with_name("watchdog.py")),
                    str(self.process.pid),
                    albedo_proc.leader_token(self.process.pid) or "",
                    str(self.profile),
                    str(self.profile / _LOCK),
                    "temporary" if self.temporary else "kept",
                ],
                stdin=reading,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError:
            os.close(writing)
        else:
            self._watchdog_fd = writing
        finally:
            os.close(reading)

    def _unwatch(self) -> None:
        """Tells the watchdog the kernel closed Chrome itself, and reaps it."""
        if self._watchdog_fd is not None:
            with contextlib.suppress(OSError):
                os.write(self._watchdog_fd, b"x")
            os.close(self._watchdog_fd)
            self._watchdog_fd = None
        if self._watchdog is not None:
            try:
                self._watchdog.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self._watchdog.kill()
                self._watchdog.wait()
            self._watchdog = None

    async def endpoint(self) -> str:
        assert self.process is not None
        active = self.profile / "DevToolsActivePort"
        while True:
            code = self.process.poll()
            if code is not None:
                raise LaunchError(
                    "Chrome exited before CDP became ready.",
                    reason="process_exited",
                    returncode=code,
                )
            try:
                with active.open("rb") as stream:
                    lines = stream.read(4096).decode("ascii").splitlines()
            except FileNotFoundError, UnicodeError:
                pass  # The file may not exist yet, or Chrome may still be writing it.
            else:
                if len(lines) >= 2 and lines[0].isdigit():
                    port = int(lines[0])
                    path = lines[1]
                    if 1 <= port <= 65535 and re.fullmatch(
                        r"/devtools/browser/[a-zA-Z0-9._-]+", path
                    ):
                        return f"ws://127.0.0.1:{port}{path}"
            await asyncio.sleep(0.05)

    @property
    def pid(self) -> int | None:
        return self.process.pid if self.process is not None else None

    def require_running(self, message: str) -> None:
        if self.process is None or self.process.poll() is not None:
            raise LaunchError(message, reason="process_exited")

    def startup_diagnostics(self) -> tuple[str, int | None]:
        return self.stderr_tail(), (
            self.process.poll() if self.process is not None else None
        )

    def stderr_tail(self) -> str:
        if self.log is None or self.log.closed:
            return ""
        self.log.seek(0, os.SEEK_END)
        self.log.seek(max(0, self.log.tell() - 8192))
        return self.log.read(8192).decode("utf-8", errors="replace")

    async def wait(self, seconds: float) -> bool:
        if self.process is None:
            return True
        deadline = asyncio.get_running_loop().time() + seconds
        while self.process.poll() is None:
            if asyncio.get_running_loop().time() >= deadline:
                return False
            await asyncio.sleep(0.05)
        return True

    def _signal(self, *, kill: bool) -> None:
        if self.process is None or self.process.poll() is not None:
            return
        with contextlib.suppress(ProcessLookupError):
            if os.name == "posix":
                # Chrome children may inherit its process group. Never signal the
                # kernel's group: start_new_session=True gave this launch its own.
                os.killpg(self.process.pid, signal.SIGKILL if kill else signal.SIGTERM)
            elif kill:
                self.process.kill()
            else:
                self.process.terminate()

    def _release(self) -> None:
        if self._released:
            return
        if self.process is not None and self.process.poll() is None:
            raise LaunchError(
                "Chrome is still alive; keeping its profile and lock.",
                reason="cleanup_failed",
                pid=self.process.pid,
                profile=str(self.profile),
            )
        self._unwatch()
        self._resources.close()
        self.log = None
        if self._lock_fd is not None:
            os.close(self._lock_fd)
            self._lock_fd = None
            (self.profile / _LOCK).unlink(missing_ok=True)
        if self.temporary:
            with contextlib.suppress(FileNotFoundError):
                shutil.rmtree(self.profile)
        self._released = True
        _LIVE.discard(self)

    async def stop(self) -> None:
        if self._released:
            return
        self._signal(kill=False)
        if not await self.wait(3):
            self._signal(kill=True)
            if not await self.wait(3):
                raise LaunchError(
                    "Chrome did not exit after termination.",
                    reason="cleanup_failed",
                    pid=self.process.pid if self.process else None,
                    profile=str(self.profile),
                )
        # Chrome's children may finish touching the profile just after the parent
        # exits. Retry only directory removal, not process creation or browser input.
        for attempt in range(5):
            try:
                self._release()
            except OSError as exc:
                if attempt == 4:
                    raise LaunchError(
                        "Chrome stopped, but profile cleanup failed.",
                        reason="cleanup_failed",
                        profile=str(self.profile),
                    ) from exc
                await asyncio.sleep(0.1)
            else:
                return

    def _wait_sync(self) -> None:
        if self.process is None:
            return
        try:
            self.process.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self._signal(kill=True)
            self.process.wait(timeout=1)

    def exit_cleanup(self) -> None:
        """Synchronous fallback for normal Python exit, not a hard-kill guarantee."""
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            self._signal(kill=False)
            self._wait_sync()
            self._release()


def _cleanup_at_exit() -> None:
    for owner in list(_LIVE):
        owner.exit_cleanup()


atexit.register(_cleanup_at_exit)


async def _finalize_spawn(
    owner: OwnedChrome,
    browser: Browser,
    *,
    headless: bool,
    idle_timeout: float | None,
) -> Browser:
    owner.require_running("Chrome exited during CDP initialization.")
    await hooks.register(browser, owned=True, headless=headless)
    if idle_timeout is not None:
        browser.close_when_idle(idle_timeout)
    return browser


def _validate_spawn_options(
    *,
    timeout: float,
    headless: bool,
    sandbox: bool,
    max_message_bytes: int,
) -> None:
    positive(timeout, "timeout")
    if not isinstance(headless, bool) or not isinstance(sandbox, bool):
        raise TypeError("headless and sandbox must be booleans")
    if (
        isinstance(max_message_bytes, bool)
        or not isinstance(max_message_bytes, int)
        or max_message_bytes < 1024
    ):
        raise ValueError("max_message_bytes must be an integer of at least 1024")
    if sandbox and hasattr(os, "geteuid") and os.geteuid() == 0:
        raise LaunchError(
            (
                "Chrome cannot use its sandbox as root. "
                "Run the kernel as an unprivileged user."
            ),
            reason="root_requires_opt_in",
            recovery=(
                "Only in an externally isolated disposable container, "
                "explicitly use sandbox=False."
            ),
        )


async def _cleanup_failed_spawn(
    exc: BaseException, owner: OwnedChrome, browser: Browser | None
) -> None:
    async def cleanup() -> None:
        try:
            if browser is not None:
                await browser.disconnect()
        finally:
            await owner.stop()

    try:
        await finish_cleanup(cleanup())
    except asyncio.CancelledError:
        raise
    except Exception as cleanup_error:  # noqa: BLE001 -- attach cleanup failure as note without masking launch error
        exc.add_note(f"Cleanup also failed: {cleanup_error}; profile={owner.profile}")


async def spawn(
    *,
    executable: str | os.PathLike[str] | None = None,
    headless: bool = True,
    profile: str | os.PathLike[str] | None = None,
    args: Sequence[str] = (),
    sandbox: bool = True,
    timeout: float = 20,
    max_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
    idle_timeout: float | None = IDLE_SECONDS,
) -> Browser:
    """Start a dedicated Chrome/Chromium and return a connected, process-owning Browser.

    Auto-detects an installed executable; headless launches prefer an installed
    chrome-headless-shell to avoid macOS Dock tiles. Uses a temporary profile, loopback
    CDP and an OS-assigned port by default; never downloads a browser or
    silently disables its sandbox. On macOS it is kept off the login keychain
    entirely, so it cannot raise the system Keychain panel, and on Linux off the
    desktop keyring, whose password prompt would hold up every page. A supplied profile
    must be empty or previously created by albedo and is preserved on close.
    ``Browser.close()`` or ``async with await spawn()`` stops owned Chrome and
    removes temporary data. ``disconnect()`` deliberately leaves it running until
    close or normal exit.

    timeout bounds startup and CDP initialization; bounded cleanup may take extra
    time. Exceptions include a diagnostic log tail. Cancelled startup is cleaned
    up before cancellation propagates; actions are never retried.

    The browser closes itself after idle_timeout seconds in which no command
    or wait ran on it and nobody gave input in its web view; None keeps it
    until close.
    """
    if idle_timeout is not None:
        positive(idle_timeout, "idle_timeout")
    _validate_spawn_options(
        timeout=timeout,
        headless=headless,
        sandbox=sandbox,
        max_message_bytes=max_message_bytes,
    )
    extra = _extra_args(args)
    binary = _executable(executable, headless=headless)
    owner = OwnedChrome(profile)
    browser = None
    try:
        async with asyncio.timeout(timeout):
            owner.start(binary, headless=headless, sandbox=sandbox, args=extra)
            endpoint = await owner.endpoint()
            browser = await connect(
                endpoint,
                max_message_bytes=max_message_bytes,
                _view=False,
                _owner=owner,
            )
            return await _finalize_spawn(
                owner, browser, headless=headless, idle_timeout=idle_timeout
            )
    except BaseException as exc:
        tail, code = owner.startup_diagnostics()
        await _cleanup_failed_spawn(exc, owner, browser)
        if isinstance(exc, (asyncio.CancelledError, KeyboardInterrupt, SystemExit)):
            raise
        if isinstance(exc, LaunchError):
            exc.details.update(
                stderr_tail=tail, executable=binary, profile=str(owner.profile)
            )
            raise
        raise LaunchError(
            "Chrome startup timed out."
            if isinstance(exc, TimeoutError)
            else "Chrome startup failed.",
            reason="startup_timeout"
            if isinstance(exc, TimeoutError)
            else "startup_failed",
            executable=binary,
            profile=str(owner.profile),
            returncode=code,
            stderr_tail=tail,
            cause=type(exc).__name__,
            timeout=timeout,
        ) from exc


def owns_resources() -> bool:
    return bool(_LIVE)


async def cleanup_all() -> None:
    if _LIVE:
        await asyncio.gather(
            *(chrome.stop() for chrome in _LIVE), return_exceptions=True
        )

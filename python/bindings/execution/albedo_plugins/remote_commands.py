"""Degraded SSH commands and the local book tracking their execution."""

import asyncio
import contextlib
import secrets
import shlex
import time
from collections.abc import Callable, Generator
from typing import NotRequired, Protocol, TypedDict, override

import albedo_hook as hook
import albedo_notices
import albedo_shell
import albedo_ssh
from albedo_api import OutputCapture, PythonApi
from albedo_plugins.run import (
    COMMAND_SCALARS,
    NOTICE_RETRY,
    RETAINED_LIMIT,
    Handle,
    PendingText,
    job_page,
    job_record,
    notices,
)


class LiveJob(TypedDict):
    """A job still running over ssh, as the supervisor lists it."""

    id: str
    command: str
    service: bool  # nothing waits on its end
    started: int  # wall-clock milliseconds
    cell: NotRequired[str | None]


def live_job(
    id: str,
    command: str,
    *,
    service: bool,
    cell: str | None = None,
) -> LiveJob:
    return {
        "id": id,
        "command": command[:COMMAND_SCALARS],
        "service": service,
        "started": time.time_ns() // 1_000_000,
        **({"cell": cell} if cell is not None else {}),
    }


class CommandHost(Protocol):
    @property
    def host(self) -> str: ...

    @property
    def target(self) -> dict[str, str | None]: ...

    def touch(self) -> None: ...


class CommandJobs:
    """Track command-mode SSH jobs through launch, completion, and retention."""

    def __init__(self, api: PythonApi, report_live: Callable[[], None]) -> None:
        self.api = api
        self._report_live = report_live
        self.live: dict[str, LiveJob] = {}
        self.active: dict[str, FallbackJob] = {}
        self.done: dict[str, FallbackJob] = {}

    def register(self, job: FallbackJob, live: LiveJob) -> None:
        self.live[job.id] = live
        self.active[job.id] = job
        self._report_live()

    def retire(self, job: FallbackJob) -> None:
        self.live.pop(job.id, None)
        self.active.pop(job.id, None)
        self.done[job.id] = job
        for id in list(self.done)[:-RETAINED_LIMIT]:
            del self.done[id]
        self._report_live()

    def holds(self, connection: CommandHost) -> bool:
        return any(job.belongs_to(connection) for job in self.active.values())

    def running_in(self, cell: str) -> list[tuple[str, str]]:
        return [
            running
            for job in self.active.values()
            if (running := job.running_in(cell)) is not None
        ]

    def records(self) -> list[dict[str, object]]:
        return [job.record() for job in (*self.active.values(), *self.done.values())]

    def read(self, job_id: str, request: dict[str, object]) -> dict[str, object] | None:
        job = self.active.get(job_id) or self.done.get(job_id)
        return None if job is None else job_page(job, request)


class FallbackProcess(asyncio.SubprocessProtocol):
    """Observe ssh's exit separately from EOF held by a surviving descendant."""

    def __init__(self, capture: OutputCapture, loop: asyncio.AbstractEventLoop) -> None:
        self.capture = capture
        self.exited: asyncio.Future[int] = loop.create_future()
        self.drained: asyncio.Future[None] = loop.create_future()
        self.transport: asyncio.SubprocessTransport

    @override
    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        assert isinstance(transport, asyncio.SubprocessTransport)
        self.transport = transport

    @override
    def pipe_data_received(self, fd: int, data: bytes) -> None:
        self.capture.write_bytes(data)

    @override
    def pipe_connection_lost(self, fd: int, exc: Exception | None) -> None:
        if fd == 1 and not self.drained.done():
            self.drained.set_result(None)

    @override
    def process_exited(self) -> None:
        code = self.transport.get_returncode()
        assert code is not None
        self.exited.set_result(code)


class FallbackJob(Handle):
    """One command over the control connection when no kernel could boot.

    The same shape as a run job: await it, tail() it, stop() it. Killing the
    ssh client cannot stop the remote side, so a deadline reports timed_out
    and says the remote effect is unknown rather than ended.
    """

    def __init__(
        self,
        book: CommandJobs,
        connection: CommandHost,
        argv: list[str],
        timeout: float,
        *,
        cell: str | None,
        cwd: str | None = None,
        env: dict[str, object] | None = None,
        stdin: str | bytes | None = None,
        shell: str | None = None,
        hooked: hook.Call | None = None,
    ) -> None:
        self._book = book
        self._loop = book.api.loop
        self.id = secrets.token_hex(16)
        self._hooked = hooked
        self.argv = argv
        self.command = shell if shell is not None else shlex.join(argv)
        self.timed_out = False
        self.exit_code: int | None = None
        self.started: float = self._loop.time()
        self.duration: float | None = None
        self.cell = cell
        self._awaited = False  # an await returned this job; its result reached them
        self._waiters = 0  # awaits still waiting; one cut short leaves the wake owed
        self._read = False
        self._announcer: asyncio.Task[None] | None = None
        self._connection = connection
        self._process: FallbackProcess | None = None
        # the remote login shell reads this line; everything in it is quoted
        steps = [
            albedo_shell.sh(t"cd {where}")
            for where in (connection.target.get("remote_cwd"), cwd)
            if where
        ]
        assignments = [f"{name}={value}" for name, value in (env or {}).items()]
        steps.append(
            shlex.join(["exec", *(["env", *assignments] if assignments else []), *argv])
        )
        data = stdin.encode() if isinstance(stdin, str) else stdin
        script = albedo_ssh.in_login_shell(" && ".join(steps))
        self.capture = book.api.capture(self.id)
        coro = self._run(connection.host, script, timeout, data)
        try:
            self._task = self._loop.create_task(coro)
        except BaseException:
            coro.close()
            self.capture.finish()
            raise
        self._task.add_done_callback(self._task_done)
        book.register(self, live_job(self.id, self.command, service=False, cell=cell))

    def _task_done(self, task: asyncio.Task[FallbackJob]) -> None:
        if task.cancelled():
            # Cancellation before the first instruction skips _run's finally.
            if self.duration is None:
                self.capture.write("[failed to launch ssh command: cancelled]\n")
                self._retire()
        else:
            # Observe failures even if nobody awaited this job.
            _ = task.exception()

    def _retire(self) -> None:
        self.capture.finish()
        self.duration = self._loop.time() - self.started
        self._connection.touch()
        self._book.retire(self)
        self._owe_unread()

    def _write_stdin(
        self, transport: asyncio.SubprocessTransport, stdin: bytes | None
    ) -> None:
        pipe = transport.get_pipe_transport(0)
        if stdin is None or not isinstance(pipe, asyncio.WriteTransport):
            return
        try:
            pipe.write(stdin)
            pipe.close()
        except Exception as error:
            self.capture.write(
                f"\n[stdin setup failed after launch: {type(error).__name__}: {error}; "
                "the remote command may still be running]\n"
            )
            raise

    async def _finish_hook(self) -> None:
        if self._hooked is None:
            return
        try:
            self.capture.write(
                await hook.job_ended(
                    self._hooked, self.exit_code, timed_out=self.timed_out
                )
            )
        except Exception as error:  # noqa: BLE001 -- hook failure must not mask job failure or skip finalization
            self.capture.write(f"\n[hooks failed open: {error}]\n")

    async def _run(
        self,
        host: str,
        script: str,
        timeout: float,
        stdin: bytes | None,
    ) -> FallbackJob:
        try:
            await self._execute(host, script, timeout, stdin)
        except (Exception, asyncio.CancelledError) as error:
            if self._process is None:
                self.capture.write(
                    f"[failed to launch ssh command: {type(error).__name__}: {error}]\n"
                )
            raise
        finally:
            self._retire()
        return self

    async def _execute(
        self, host: str, script: str, timeout: float, stdin: bytes | None
    ) -> None:
        transport, process = await self._loop.subprocess_exec(
            lambda: FallbackProcess(self.capture, self._loop),
            *albedo_ssh.base(host),
            host,
            script,
            stdin=asyncio.subprocess.DEVNULL
            if stdin is None
            else asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            env=albedo_ssh.env(host),
        )
        self._process = process
        try:
            self._write_stdin(transport, stdin)
            try:
                self.exit_code = await asyncio.wait_for(
                    asyncio.shield(process.exited), timeout
                )
                with contextlib.suppress(asyncio.TimeoutError):
                    await asyncio.wait_for(asyncio.shield(process.drained), timeout=1.0)
            except TimeoutError:
                self.timed_out = True
                with contextlib.suppress(ProcessLookupError):
                    transport.kill()
                self.exit_code = await asyncio.shield(process.exited)
                self.capture.write(
                    f"\n[deadline exceeded after {timeout:g}s; "
                    "the ssh client was killed; "
                    "the remote command may still be running]"
                )
        finally:
            transport.close()
            await self._finish_hook()

    @property
    def host(self) -> str:
        """The SSH host this fallback command runs on."""
        return self._connection.host

    def belongs_to(self, connection: CommandHost) -> bool:
        """Whether this job keeps the given connection from idling out."""
        return self._connection is connection

    def running_in(self, cell: str) -> tuple[str, str] | None:
        """The command to display when cancelling a cell that started it."""
        if self.cell == cell and self.exit_code is None:
            return self.id, f"{self.command} on {self.host}"
        return None

    def record(self) -> dict[str, object]:
        """An SSH command-mode job as the daemon lists it."""
        return job_record(self)

    @property
    def _unreported(self) -> bool:
        """Finished, and its result has reached no one yet."""
        return not self._read and not self._awaited and not self._waiters

    def _owe_unread(self) -> None:
        """Start the finished command's wake unless its result reached someone."""
        if not self._unreported:
            return
        if self._announcer is None or self._announcer.done():
            self._announcer = self._loop.create_task(self._announce())

    async def _announce(self) -> None:
        """Post this command's notice to the session's inbox, withdrawn
        (`notices`) once its result is read."""
        call = self._book.api.host
        posted = albedo_notices.key()
        while self._unreported and call is not None:
            try:
                await call("jobs.completed", {"key": posted, **self._notice()})
            except self._book.api.HostError as error:
                code = getattr(error, "code", "")
                if code == "unknown":
                    # The post may have committed. A read during backoff
                    # must withdraw it even if we never retry.
                    notices.watch(call, posted, lambda: not self._unreported)
                if code in ("not_found", "unknown"):
                    await asyncio.sleep(NOTICE_RETRY)
                    continue
                self.capture.write(f"\n[completion notice not delivered: {error}]\n")
                return
            except Exception:  # noqa: BLE001 -- stop retrying when kernel is shutting down; result stays on handle
                return  # the kernel is going away; the result stays on the handle
            notices.watch(call, posted, lambda: not self._unreported)
            return

    def _notice(self) -> dict[str, object]:
        """The wake turn's display text, model text, and the facts behind both."""
        command = self.command[:200] + ("..." if len(self.command) > 200 else "")
        outcome = (
            "timed out"
            if self.timed_out
            else f"exit_code={self.exit_code}"
            if self.exit_code is not None
            else "failed to launch"
            if self._process is None
            else "exit status unknown"
        )
        seconds = (
            f"{self.duration:.1f}s" if self.duration is not None else "unknown duration"
        )
        display = (
            f"job finished on {self._connection.host} ({outcome}, {seconds}): {command}"
        )
        text = (
            f"<system-note>a background command finished on {self._connection.host}"
            f" (ssh command mode, {outcome}, {seconds}): {command}."
            f" read its output with .tail() or output.read({self.id!r});"
            f" {albedo_notices.IDLE}</system-note>"
        )
        return {
            "display": display,
            "text": text,
            "id": self.id,
            "exit_code": self.exit_code,
            "timed_out": self.timed_out,
            "duration": self.duration,
            "host": self._connection.host,
        }

    @override
    def __await__(self) -> Generator[object, None, FallbackJob]:
        return self._wait().__await__()

    async def _wait(self) -> FallbackJob:
        """Wait for the command; an await cut short leaves its wake owed."""
        self._waiters += 1
        try:
            await asyncio.shield(self._task)
        except Exception:
            self._awaited = True
            notices.poke()
            raise
        else:
            self._awaited = True
            notices.poke()
        finally:
            self._waiters -= 1
            if self._task.done():
                self._owe_unread()
        return self

    def text(self, *, check: bool = True) -> PendingText:
        """Wait for the command and return its whole output as plain text:
        escape codes dropped, a redrawn line at its last draw. Nonzero
        exits and timeouts raise JobFailed unless check=False."""
        return PendingText(lambda: self._text(check=check))

    async def stop(self) -> None:
        """End the ssh client; the remote command's fate is reported, not assumed."""
        self._read = True  # an explicit stop is its own report; no wake is owed
        # A stop can arrive before the spawn produced a process, but a spawn
        # that never does must not spin here forever.
        for _ in range(500):
            if self._process is not None or self._task.done():
                break
            await asyncio.sleep(0.01)
        process = self._process
        if process is not None and process.transport.get_returncode() is None:
            process.transport.terminate()
            try:
                await asyncio.wait_for(asyncio.shield(process.exited), 2.0)
            except TimeoutError:
                process.transport.kill()
            self.capture.write(
                "\n[stopped locally; the remote command may still be running]"
            )
        if hasattr(self, "_task"):
            with contextlib.suppress(Exception):  # noqa: AL010 -- drain stopped fallback job task
                await self._task

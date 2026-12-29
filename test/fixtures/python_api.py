"""A kernel API with isolated plugin registrations for binding tests."""

import asyncio
from collections.abc import Callable, Sequence

import albedo_cells
from albedo_api import (
    Cleanup,
    Host,
    HostError,
    OutputCapture,
    PythonApi,
    Send,
    StopJobHandler,
)


def plugin_api(
    loop: asyncio.AbstractEventLoop,
    host: Host,
    error_type: type[HostError],
    capture: Callable[[str], OutputCapture],
    preview: int,
    send: Send,
    on_shutdown: Callable[[Cleanup], None],
    background_handle: Callable[[type[object]], None],
    version: int = 1,
    modules: Sequence[str] = (),
    *,
    on_stop_job: Callable[[StopJobHandler], None] = lambda _: None,
) -> PythonApi:
    return PythonApi(
        loop,
        host,
        error_type,
        capture,
        preview,
        send,
        on_shutdown,
        background_handle,
        watch_output=lambda *_: None,
        forget_output=lambda _: None,
        attach_media=albedo_cells.attach_media,
        attach_image=albedo_cells.attach_media,
        require_images=albedo_cells.require_images,
        host_now=lambda *_: {},
        on_stop_job=on_stop_job,
        cell=lambda: None,
        cell_ended=lambda: False,
        on_cell_jobs=lambda _: None,
        on_event=lambda *_: None,
        on_job_view=lambda _: None,
        on_attach=lambda _: None,
        owns_resources=lambda _: None,
        namespace={},
        bounded=albedo_cells.bounded,
        on_state=lambda *_: None,
        active_media_cell=albedo_cells.active_media_cell,
        attach_host_media=albedo_cells.attach_host_media,
        version=version,
        modules=modules,
    )

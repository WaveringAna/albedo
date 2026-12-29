"""Plugin entrypoint and `browser` namespace binding for the CDP browser plugin."""

import sys
from types import ModuleType
from typing import override

import albedo_trace
from albedo_plugins.browser import hooks
from albedo_plugins.browser.errors import BrowserError
lazy from albedo_api import PythonApi

_PACKAGE = "albedo_plugins.browser"


class BrowserApi:
    """Browser CDP control for Chrome and Chromium."""

    _METHODS = ("spawn", "connect", "render", "find", "one")

    def __getattr__(self, name: str) -> object:
        if name not in self._METHODS:
            raise AttributeError(name)
        return getattr(sys.modules[_PACKAGE], name)

    @override
    def __dir__(self) -> list[str]:
        return [*super().__dir__(), *self._METHODS]

    @override
    def __repr__(self) -> str:
        return "<browser api: spawn(), connect(), render(), find(), one()>"


browser = BrowserApi()

# Register module alias so `import browser` works alongside the `browser` binding
sys.modules["browser"] = sys.modules[_PACKAGE]


def _loaded_launch() -> ModuleType | None:
    return sys.modules.get(f"{_PACKAGE}.launch")


async def _close_launched() -> None:
    """End the browsers this kernel launched, if it ever launched one."""
    launch = _loaded_launch()
    if launch is not None:
        await launch.cleanup_all()


def owns_resources() -> bool:
    launch = _loaded_launch()
    return launch is not None and launch.owns_resources()


def setup(api: PythonApi) -> dict[str, object]:
    hooks.host = api.host
    api.on_attach(hooks.register_again)
    hooks.attach_media = api.attach_media
    hooks.unobserved = albedo_trace.unobserved
    # The kernel runs shutdown callbacks independently, in reverse order.
    api.on_shutdown(_close_launched)
    api.on_shutdown(hooks.unregister_all)
    api.owns_resources(owns_resources)
    return {
        "browser": browser,
        "BrowserError": BrowserError,
    }

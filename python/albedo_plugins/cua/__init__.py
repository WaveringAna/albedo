"""Native desktop GUI automation through cua-driver.

The plugin speaks MCP JSON-RPC 2.0 over a persistent `cua-driver mcp` stdio
subprocess per kernel session, so snapshot element tokens and session state stay
alive across cells and are reaped automatically when the kernel exits or calls
`await cua.close()`. Cua Spaces, over cua-spacesd rather than the driver, live in
`cua_spaces` and appear as `cua.spaces`.
"""

from albedo_plugins.cua.api import Cua, Window, cua, setup
from albedo_plugins.cua.driver import _settings, configured
from albedo_plugins.cua.observation import Observation, find, one, render
from albedo_plugins.cua_context import STATE as _STATE
from albedo_plugins.cua_context import CuaError
lazy import albedo_ws as albedo_ws

__all__ = [
    "_STATE",
    "Cua",
    "CuaError",
    "Observation",
    "Window",
    "_settings",
    "configured",
    "cua",
    "find",
    "one",
    "render",
    "setup",
]

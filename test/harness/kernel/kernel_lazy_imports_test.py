"""Check the spare's import budget and lazy imports after workspace adoption."""

import json
import sys
import tempfile
from pathlib import Path

import subproc

ROOT = Path(__file__).resolve().parents[3]
PYTHON = ROOT / "python"

# Boot as a spare does, with every plugin module a session might load, leave
# sys.path as albedo_cells.main does, then import every submodule of each
# plugin package that booted.
PROBE = """
import importlib
import pkgutil
import sys

sys.path.insert(0, sys.argv[1])
import albedo_plugins
import albedo_spare

albedo_spare.preimport(
    [info.name for info in pkgutil.iter_modules(albedo_plugins.__path__)]
)
import albedo_layout
albedo_layout.enter_workspace()
packages = [
    module
    for name, module in list(sys.modules.items())
    if name.startswith("albedo_plugins.") and hasattr(module, "__path__")
]
failures = []
for package in packages:
    for info in pkgutil.iter_modules(package.__path__, package.__name__ + "."):
        path = list(sys.path)
        try:
            importlib.import_module(info.name)
        except ImportError as error:
            failures.append(f"{info.name}: {error}")
        finally:
            sys.path[:] = path
print("\\n".join(failures))
"""


def test_lazy_plugin_modules_import_after_the_workspace_enters_sys_path() -> None:
    with tempfile.TemporaryDirectory() as workspace:
        result = subproc.run(
            [sys.executable, "-c", PROBE, str(PYTHON)],
            cwd=workspace,
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "", result.stdout


# Keep optional helpers out of the spare, including when a plugin imports
# another plugin. Only preload actual bindings in place of their lazy helpers.
FORBIDDEN_AT_PRELOAD = (
    "urllib.request",
    "urllib.parse",
    "ipaddress",
    "http.client",
    "albedo_proxy_http",
    "albedo_cell_invoke",
    "albedo_passages",
    "albedo_ws",
    "albedo_plugins.run_process",
    "albedo_plugins.remote_ref",
    "albedo_plugins.cua_spaces",
    "albedo_plugins.mcp_filters",
    "albedo_plugins.hooks_runtime",
    "albedo_plugins.browser.launch",
    "albedo_plugins.browser.cdp",
    "albedo_plugins.browser.page",
    "bz2",
    "compression.zstd",
    "difflib",
    "dill",
    "getopt",
    "lzma",
    "pydantic",
    "shutil",
    "sqlite3",
    "tempfile",
    "uuid",
)
SKIP_PRELOAD = (
    "colab_models",
    "cua_spaces",
    "mcp_filters",
    "hooks_runtime",
    "remote_ref",
    "run_process",
)

PRELOAD_PROBE = """
import json
import pkgutil
import sys

sys.path.insert(0, sys.argv[1])
import albedo_plugins
import albedo_spare

skip = set(json.loads(sys.argv[2]))
forbidden = json.loads(sys.argv[3])
plugins = [
    info.name
    for info in pkgutil.iter_modules(albedo_plugins.__path__)
    if info.name not in skip
]
albedo_spare.preimport(plugins)
print(json.dumps([name for name in forbidden if name in sys.modules]))
"""


def test_spare_preload_keeps_lazy_and_http_modules_unloaded() -> None:
    """Catch an eager import in any preloaded plugin or kernel module that
    would inflate every forked kernel's zygote."""
    result = subproc.run(
        [
            sys.executable,
            "-I",
            "-c",
            PRELOAD_PROBE,
            str(PYTHON),
            json.dumps(SKIP_PRELOAD),
            json.dumps(FORBIDDEN_AT_PRELOAD),
        ],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    loaded = json.loads(result.stdout)
    assert loaded == [], f"spare preload eagerly imported: {loaded}"


def test_moved_bindings_keep_snapshot_names_and_ignore_workspace_shadows(
    tmp_path: Path,
) -> None:
    (tmp_path / "albedo_cell_invoke.py").write_text(
        "raise AssertionError('workspace shadow loaded')\n"
    )
    workspace_package = tmp_path / "albedo_plugins"
    workspace_package.mkdir()
    (workspace_package / "run_shims.py").write_text(
        "raise AssertionError('workspace shadow loaded')\n"
    )
    probe = """
import importlib
import pickle
import sys

sys.path.insert(0, sys.argv[1])
import albedo_spare
albedo_spare.preimport(["agents"])
assert "albedo_plugins.run_shims" not in sys.modules
assert "albedo_cell_invoke" not in sys.modules

import albedo_layout
import albedo_plugins
albedo_layout.enter_workspace()
locations = albedo_plugins.__spec__.submodule_search_locations
assert list(locations) == albedo_plugins.__path__
agent = importlib.import_module("albedo_plugins.agents").Agent
assert pickle.loads(b"calbedo_plugins.agents\\nAgent\\n.") is agent
importlib.import_module("albedo_plugins.run_shims")
importlib.import_module("albedo_cell_invoke")
group = importlib.import_module("albedo_proc").Group
assert pickle.loads(b"calbedo_proc\\nGroup\\n.") is group
"""
    result = subproc.run(
        [sys.executable, "-I", "-c", probe, str(PYTHON)],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    assert result.returncode == 0, result.stderr

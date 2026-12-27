//// Native desktop GUI automation via cua-driver.

import albedo_sdk/extension
import albedo_sdk/rpc
import albedo_sdk/settings
import gleam/dynamic/decode

/// The kernel's Python reads these through `cua.settings`
/// (`albedo_plugins/cua/api.py`); they are declared here so the daemon can list
/// and save them.
fn config_section() -> settings.Section(Nil) {
  settings.section(
    "cua",
    "desktop automation (cua-driver)",
    settings.Tools,
    [
      settings.field(settings.optional_text(
        "executable",
        "driver",
        "The cua-driver executable. $ALBEDO_CUA_DRIVER and $CUA_DRIVER_PATH come first; unset looks in the usual install places and on PATH.",
      )),
      settings.field(settings.optional_text(
        "socket",
        "socket",
        "The socket cua-driver is started with (--socket). $ALBEDO_CUA_SOCKET comes first; unset uses the driver's own.",
      )),
      settings.field(settings.map(
        "computers",
        "spaces computers",
        "Computers that provide Cua Spaces, by name: the address of each one's cua-spacesd (host:port, port 3211 by default). Each token comes from $CUA_ENV_TOKEN_<NAME>, else $CUA_ENV_TOKEN.",
      )),
    ],
    decode.success(Nil),
    Ok,
  )
}

pub fn extension() -> extension.Extension {
  extension.configured_python_module(
    "cua",
    "Control native desktop GUI apps through cua-driver, and Cua Spaces through cua-spacesd, from Python.",
    "cua",
    "cua drives native desktop apps through cua-driver ($ALBEDO_CUA_DRIVER, $CUA_DRIVER_PATH, the \"cua\" section of extensions.json, or cua-driver on PATH; cua.configure(executable=..., socket=...) overrides it). await cua.apps() lists apps, await cua.windows(pid=None) lists Window handles, win = await cua.window(target=None, window_id=None, app=None, title=None) resolves one Window handle, and await cua.launch(name_or_bundle_id, **options) starts an app in the background. snap = await win.observe() (or await cua.observe(window_or_pid, window_id=None) or await cua.desktop()) snapshots a window or the primary desktop, attaches its screenshot to the cell, and snap.render(), snap.find(...), and snap.one(...) (or cua.render(snap), cua.find(snap, ...), cua.one(snap, ...)) inspect its elements. await win.zoom(x1, y1, x2, y2) (or await cua.zoom(target, x1, y1, x2, y2)) crops a high-res region and attaches it. Act in the background by default on a Window handle (`await win.click(...)`, `await win.type_text(...)`, etc.) or via await cua.click(target, element_or_x=None, y=None, **options), await cua.double_click(...), await cua.right_click(...), await cua.move(target, x, y), await cua.drag(target, from_x, from_y, to_x, to_y, **options), await cua.scroll(target, x, y, direction=\"down\", **options), await cua.type_text(target, text, **options), await cua.set_value(target, value, **options), await cua.press_key(target, key, **options), await cua.hotkey(target, *keys, **options), await cua.menu(target, *path), await cua.frame(target, x, y, width, height), await cua.focus(target), and await cua.kill(target). await cua.clipboard(text=None, file_path=None, image_path=None) reads or writes the system clipboard; await cua.permissions(prompt=False) and await cua.health() inspect permissions and health; await cua.start_recording(output_dir, record_video=False), await cua.stop_recording(), and await cua.recording_state() manage trajectory and screen recordings. await cua.verify(target, expect, **options) checks postconditions, await cua.tools() lists raw driver tools, await cua.call(tool, arguments=None, **kwargs) calls any tool, and await cua.close() ends the driver session. cua.spaces reaches Cua Spaces natively over each computer's cua-spacesd (gRPC-Web, port 3211), without the cua CLI. Computers come from the \"computers\" table of the \"cua\" section of extensions.json ({name: \"host:port\"}), each token from $CUA_ENV_TOKEN_<NAME> or $CUA_ENV_TOKEN. await cua.spaces.computers() lists them with online status, and pc = cua.spaces.computer(name_or_address, token=None) opens one. await pc.spaces() lists its Spaces; sp = await pc.create(name=None, image=\"linux\", kind=None, runtime=None, cpus=None, memory_mb=None, disk_gb=None) creates one; await pc.start(sp), await pc.stop(sp) and await pc.remove(sp) (or sp.start(), sp.stop(), sp.remove()) power it and delete it. A Space created in this kernel is reached through the computer's tunnel; for another, pc.space(name, port=..., token=...) names its spacesd port on that computer, and cua.spaces.connect(url, token=None) opens a spacesd by URL. On a Space: await sp.exec(program, *args, cwd=None, env=None, user=None, timeout=60) runs without a shell and returns exit_code, stdout, stderr, timed_out and signal; shot = await sp.screenshot(max_dimension=None) attaches and returns the PNG bytes (shot.width, shot.height); await sp.click(x, y, button=\"left\", count=1), sp.double_click(x, y), sp.right_click(x, y), sp.move(x, y), sp.drag(x1, y1, x2, y2) and sp.scroll(x, y, direction=\"down\", amount=3) take pixels of the latest screenshot (screen points before one); await sp.type_text(text), sp.press_key(key) and sp.hotkey(*keys) type; await sp.upload(local_path_or_bytes, path) and await sp.download(path, dest=None) copy files; await sp.call(\"Service/Method\", request) and pc.call(...) reach any cua.env.v1 RPC with proto field names. Failures raise CuaError.",
    [],
    settings.declaration(config_section()),
    [
      rpc.settings_tables_route("cua", ["cua"], ["executable", "socket"], [
        "computers",
      ]),
    ],
  )
}

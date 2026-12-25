# albedo_ext_cua

`albedo_ext_cua` exposes native desktop automation to Python through
`cua-driver`, and Cua Spaces through `cua-spacesd`. The `cua` extension is off
by default, has no extension dependencies, and declares no capabilities or
tables.

- [`extension`](src/albedo_ext_cua.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_cua/extension.gleam) registers the `cua`
  Python module and its settings section.
- [`cua/`](../../python/albedo_plugins/cua/__init__.py) splits the driver
  binding across [`api.py`](../../python/albedo_plugins/cua/api.py) (`Cua`,
  `Window`, and `setup`),
  [`driver.py`](../../python/albedo_plugins/cua/driver.py) (persistent
  `cua-driver` subprocess and JSON-RPC communication), and
  [`observation.py`](../../python/albedo_plugins/cua/observation.py)
  (`Observation`, `find`, `one`, and `render`).
- [`cua_context.py`](../../python/albedo_plugins/cua_context.py) shares the
  active settings reader, media callback and `CuaError` between the driver and
  Spaces. Both read the current callbacks installed by `setup`.
- [`cua_spaces.py`](../../python/albedo_plugins/cua_spaces.py) is `cua.spaces`,
  the cua-spacesd client. `cua/api.py` imports it on the first use of
  `cua.spaces`, not at kernel boot, because importing it costs a kernel about
  350 KB of heap. Only sessions with the `cua` extension enabled load the plugin
  at all. Keep it out of `cua`'s eager module-level imports. A top-level
  `albedo_*` module that `cua_spaces.py` needs must be imported by
  `cua/__init__.py` itself, since the kernel's own directory has left `sys.path`
  by then.

## Driver and actions

- `cua.configure(executable=..., socket=...)` takes precedence over
  `$ALBEDO_CUA_DRIVER`, `$CUA_DRIVER_PATH`, `$ALBEDO_CUA_SOCKET`, `"cua"` fields
  in `extensions.json`, and `PATH` lookup. The daemon sends the saved fields
  through `cua.settings`. Call `await cua.close()` to end the driver session.
  The
  [helper supervisor](../../python/runtime/process/albedo_helper_lifetime.py)
  also stops the driver process group if the kernel exits abruptly.
- `apps`, `windows`, and `window` return `Window` handles. `observe` and
  `desktop` capture element trees and attach screenshots to the cell. `render`,
  `find`, and `one` inspect observations, and `zoom` captures cropped regions.
- `Window` methods default to background delivery, whereas desktop calls on
  `cua` default to foreground delivery.
- Each `Window` method calls the `cua` method of the same name with the window
  as its first argument. Most pass their own `locals()` by name, so give a
  parameter the same name, kind, default and annotation in both, and set no
  local before the call. The
  [binding test](../../test/harness/plugins/cua_plugin_test.py) fails when they
  drift.
- Additional helpers expose `clipboard`, `permissions`, `health`,
  `start_recording`, `stop_recording`, `recording_state`, `verify`, `tools`, and
  `call`. Driver failures raise `CuaError`.

## Spaces

`cua.spaces` talks to `cua-spacesd` directly, without the `cua` CLI. The
[Spaces binding](../../python/albedo_plugins/cua_spaces.py) owns it. spacesd
serves gRPC-Web over HTTP/1.1 on port 3211 and accepts only binary protobuf. The
binding writes the protobuf wire format itself, because the kernel ships no
protobuf library. It reads the message descriptors from the server's gRPC
reflection the first time it calls a service. A table in the binding,
`_BOOTSTRAP`, describes the descriptor, reflection and `google.rpc.Status`
messages it needs to read the rest. Requests and responses are dicts keyed by
proto field names, and `call("Service/Method", request)` reaches any
`cua.env.v1` RPC. The token goes in `authorization: Bearer <token>`. See the
[protocol reference](https://cua.ai/docs/cua-sdk/reference/protocol).

The binding is written against `cua.env.v1` protocol version 1, revision 13
(`PROTOCOL` in the binding). Before the first call on each computer or Space
other than `GetCapabilities`, it reads `GetCapabilities` once and compares the
server's `protocol_version` and `protocol_revision`. A different version or an
older revision raises `CuaError` with code `protocol_mismatch`, naming the
`built_against` and `server` protocols, on that call and every later one. A
newer revision of the same version warns once with a `RuntimeWarning`, because
revisions are additive. When you raise `PROTOCOL`, regenerate the test schema
with `test/manual/live/cua_spaces_schema.py`: a unit test checks that the two
agree.

A computer is the spacesd of a host that provides Spaces. The `computers` table
of the `cua` section in `extensions.json` names them, for example
`{"vassago": "100.64.0.16:3211"}`, and the daemon sends it through
`cua.settings` with the driver fields. A token comes from the `token=` argument,
then `$CUA_ENV_TOKEN_<NAME>`, then `$CUA_ENV_TOKEN`. Do not put tokens in
`extensions.json` or in URLs: the env token grants full control of the computer.

`Computer` lists, creates, powers and deletes Spaces through
`HostSpacesService`. `create` asks for a routed Space. The host answers with a
loopback port and a token for the new Space's spacesd. The binding keeps both in
the kernel and reaches that port through the host's `TunnelService.Forward`. A
WebSocket to `/tunnel` carries one TCP connection to the Space's spacesd. A
forward ticket is reused until a minute before it expires.

HTTP/1.1 connections, direct or tunnelled, stay open between requests and are
reused while idle for less than 20 seconds. spacesd closes a connection after
about 30 idle seconds. Before reusing one, the binding checks that spacesd has
not closed it or written to it. A request lost with its connection is sent once
more only when no byte of it was written, or when it only reads: the RPCs in
`READ_ONLY` in the binding, and signed-URL downloads. Any other lost request
raises `CuaError` with code `unreachable`, because spacesd may already have run
it. A cancelled request closes its connection, so spacesd stops a command whose
`exec` was cancelled. A namespace save keeps no connections, and kernel shutdown
closes the idle ones. The binding has no telemetry: it connects only to the
spacesd addresses it is given.

A Space the binding did not create, such as one made by `cua sb create` on the
host, has no route until the caller gives one with
`computer.space(name, port=..., token=...)`. The host's RPCs do not return those
ports or tokens. Without a route, Space calls raise `CuaError` with code
`endpoint_unknown`.

`Space` runs commands with `ProcessService.StartProcess` and waits for the end
event. It captures the screen with `ComputerService.Screenshot` and attaches the
image to the cell. Pointer coordinates are pixels of the handle's latest
screenshot, sent with its `screenshot_id`, or screen points before the first
one. File copies use `FilesystemService.CreateSignedUrl` and a plain `PUT` or
`GET` on `/files`. gRPC failures raise `CuaError` with the status name as `code`
and the fields of spacesd's `ErrorInfo` as details.

## Related pages

- [The detached kernel](../../robot-docs/kernel.md)
- [Files extension](../files/README.md)
- [All robot docs](../../robot-docs/README.md)

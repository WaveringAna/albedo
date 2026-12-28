//// A configured MCP server's call through the session's bundle, against the
//// fake stdio server: the progress the server reports reaches the caller's
//// `forward`, cancelling the call by its key cancels it on the server, and
//// the server's `maxCallTimeoutMs` ends a call however much it reports. An
//// editor's server goes the same way through the `editor_mcp` route the
//// editor extension prepares: its progress reaches the calling session's
//// kernel as `mcp_progress` frames, and `editor_mcp.cancel` cancels the call
//// on the server. An editor's server that does not start is warned about
//// and leaves the others callable. This is the daemon side of `mcp.call` without a kernel;
//// the kernel's side is in test/harness/mcp/mcp_progress_test.py, and the
//// client's own rules are in extensions/mcp/test and mcp_conformance_test.

import albedo/assembly/composition/mcp_owner_support
import albedo/support/scratch
import albedo_clock
import albedo_ext_mcp/host/bundle.{type Bundle}
import albedo_ext_mcp/protocol/progress
import albedo_ext_mcp/servers/servers
import albedo_ports/subprocess
import albedo_property/poll
import albedo_sdk/capabilities
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/mcp_check
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A bundle of one configured server, `fake`, running the fake stdio server
/// with `control` as its control directory and an optional call ceiling.
fn prepared(control: String, max_call_timeout_ms: Option(Int)) -> Bundle {
  let assert Ok(python) = subprocess.on_path("python3")
  let server =
    servers.Server(
      transport: servers.Stdio(
        command: python,
        arguments: [absname("../../e2e/fake_mcp_server.py")],
        cwd: None,
        environment: dict.from_list([
          #("FAKE_MCP_CONTROL", servers.Literal(control)),
        ]),
      ),
      enabled: True,
      enabled_tools: None,
      disabled_tools: [],
      channel: False,
      startup_timeout_ms: 20_000,
      call_timeout_ms: 1000,
      max_call_timeout_ms:,
    )
  let config =
    servers.Config(
      servers: dict.from_list([#("fake", server)]),
      retry_ms: servers.default_retry(),
    )
  let assert Ok(prepared) =
    bundle.prepare(
      config,
      fn() { Ok(capabilities.unscoped()) },
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      extension.preparation_owner(process.self()),
      None,
    )
  let assert Ok(Nil) = bundle.adopt(bundle.closer(prepared))
  prepared
}

/// Calls `fake/echo` with `message` under `key`: the bundle's answer, the
/// progress it forwarded, and how long the call took in milliseconds.
fn call(
  prepared: Bundle,
  message: String,
  key: String,
) -> #(Result(Dynamic, String), List(progress.Progress), Int) {
  let forwarded = process.new_subject()
  let started = albedo_clock.monotonic_ms()
  let answer =
    bundle.call(
      bundle.servers(prepared),
      "fake/echo",
      dict.from_list([#("message", dynamic.string(message))]),
      key,
      process.send(forwarded, _),
    )
    |> result.map(fn(called) { called.result })
    |> result.map_error(fn(error) { error.1 })
  #(answer, drain(forwarded, []), albedo_clock.monotonic_ms() - started)
}

fn drain(subject: process.Subject(a), held: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..held])
    Error(Nil) -> list.reverse(held)
  }
}

/// The methods the fake server was sent, oldest first.
fn seen(control: String) -> List(String) {
  string.split(scratch.read(control, "seen"), "\n")
}

fn await(check: fn() -> Bool, what: String, remaining: Int) -> Nil {
  case poll.eventually(remaining, 50, check) {
    True -> Nil
    False -> panic as what
  }
}

pub fn a_call_forwards_the_progress_its_server_reports_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let prepared = prepared(control, None)
  // Three steps 0.6 s apart: longer than the 1 s idle wait in all, and
  // reported at most once a second.
  let #(answer, forwarded, _) = call(prepared, "progress 3 0.6", "steps")
  let assert Ok(_) = answer
  let assert [first, ..] = forwarded
  assert first
    == progress.Progress(1.0, option.Some(3.0), option.Some("step 1 of 3"))
  assert list.window_by_2(forwarded)
    |> list.all(fn(pair) { { pair.0 }.progress <. { pair.1 }.progress })
  bundle.close(bundle.closer(prepared))
  scratch.cleanup(control)
}

pub fn a_call_cancelled_by_its_key_is_cancelled_on_the_server_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let prepared = prepared(control, None)
  let served = bundle.servers(prepared)
  let forwarded = process.new_subject()
  let answered = process.new_subject()
  process.spawn(fn() {
    let started = albedo_clock.monotonic_ms()
    let answer =
      bundle.call(
        served,
        "fake/echo",
        dict.from_list([#("message", dynamic.string("endless"))]),
        "k1",
        process.send(forwarded, _),
      )
    process.send(answered, #(
      result.is_error(answer),
      albedo_clock.monotonic_ms() - started,
    ))
  })
  // The call runs, and forwards its progress, before anything is cancelled.
  let assert Ok(_) = process.receive(forwarded, 10_000)
  // Another call's key leaves this one running.
  let _ = bundle.cancel(served, "fake/echo", "another call")
  // A following request is the ordering point: the actor has handled the
  // no-op cancel before it can send this request to the server.
  let assert Ok(_) =
    bundle.call(
      served,
      "fake/echo",
      dict.from_list([#("message", dynamic.string("cancel probe"))]),
      "cancel probe",
      fn(_) { Nil },
    )
  assert !list.contains(seen(control), "notifications/cancelled")
  assert bundle.cancel(served, "fake/echo", "k1")
  let assert Ok(#(True, took)) = process.receive(answered, 10_000)
  assert took < 5000
  await(
    fn() { list.contains(seen(control), "notifications/cancelled") },
    "the cancelled call was not cancelled on the server",
    10_000,
  )
  bundle.close(bundle.closer(prepared))
  scratch.cleanup(control)
}

pub fn a_server_ceiling_ends_a_call_however_much_it_reports_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let prepared = prepared(control, Some(2000))
  let #(answer, forwarded, took) = call(prepared, "endless", "k2")
  let assert Error(message) = answer
  assert string.contains(message, "timed out")
  assert took >= 2000
  assert took < 6000
  assert list.length(forwarded) >= 2
  await(
    fn() { list.contains(seen(control), "notifications/cancelled") },
    "the call past its ceiling was not cancelled on the server",
    10_000,
  )
  bundle.close(bundle.closer(prepared))
  scratch.cleanup(control)
}

/// Answers an `editor_mcp` route method with its arguments.
type Route =
  fn(String, json.Json) -> Result(json.Json, #(String, String))

/// The `editor_mcp` route of session `caller`, whose editor supplied the fake
/// stdio server as `fake` with `control` as its control directory. Each frame
/// it posts to a kernel goes to `frames`. The second value closes it.
fn editor_route(
  control: String,
  frames: process.Subject(#(String, String, String)),
) -> #(Route, fn() -> Nil) {
  let overlay =
    editor_mcp.Overlay(
      [mcp_owner_support.fake_editor_server("fake", control)],
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      fn(_) { Nil },
      fn(_, _) { Nil },
    )
  let #(managed, context) = mcp_owner_support.prepare_editor(overlay, frames)
  let assert Ok(route) = list.key_find(managed.routes, "editor_mcp")
  let call = fn(method, args) {
    let assert Ok(args) = json.parse(json.to_string(args), decode.dynamic)
    route(context, method, args)
  }
  #(call, managed.close)
}

/// One editor server that does not start leaves the others callable, and
/// the preparation reports it to the host with the kind and the reason its
/// warning gives, so clients and the session say the same.
pub fn an_editor_server_that_does_not_start_leaves_the_others_callable_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let reported = process.new_subject()
  let overlay =
    editor_mcp.Overlay(
      [
        mcp_owner_support.fake_editor_server("fake", control),
        editor_mcp.McpServer("gone", "/nonexistent/albedo-mcp-server", [], []),
      ],
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      process.send(reported, _),
      fn(_, _) { Nil },
    )
  let #(managed, context) =
    mcp_owner_support.prepare_editor(overlay, process.new_subject())
  assert managed.warnings
    == [
      "MCP server 'gone' is unavailable (/nonexistent/albedo-mcp-server is not a file); its tools join the session once it connects",
    ]
  assert process.receive(reported, 0)
    == Ok([
      #(
        "gone",
        editor_mcp.Unavailable(mcp_check.Failure(
          mcp_check.Unstartable,
          "/nonexistent/albedo-mcp-server is not a file",
        )),
      ),
    ])
  // The editor's servers bring the routes that serve them, and only then.
  assert list.map(managed.routes, fn(route) { route.0 })
    == [
      "editor_mcp", "editor_mcp_events", "editor_mcp_channels",
      "editor_mcp_resources",
    ]
  let assert Ok(route) = list.key_find(managed.routes, "editor_mcp")
  let assert Ok(args) =
    json.parse(json.to_string(echo_args("hello", "k")), decode.dynamic)
  let assert Ok(_) = route(context, "editor_mcp.call", args)
  managed.close()
  scratch.cleanup(control)
}

/// The `editor_mcp.call` arguments for `fake/echo` with `message`, under
/// `key`.
fn echo_args(message: String, key: String) -> json.Json {
  json.object([
    #("name", json.string("fake/echo")),
    #("arguments", json.object([#("message", json.string(message))])),
    #("progress", json.string(key)),
  ])
}

pub fn an_editor_servers_progress_reaches_the_calling_kernel_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let frames = process.new_subject()
  let #(route, close) = editor_route(control, frames)
  let assert Ok(_) =
    route("editor_mcp.call", echo_args("progress 3 0.6", "steps"))
  let assert [first, ..] as posted = drain(frames, [])
  let expected =
    progress.Progress(1.0, Some(3.0), Some("step 1 of 3"))
    |> progress.to_json("steps", _)
    |> json.to_string
  assert first == #("caller", "mcp_progress", expected)
  assert list.all(posted, fn(frame) {
    frame.0 == "caller"
    && frame.1 == "mcp_progress"
    && string.contains(frame.2, "\"key\":\"steps\"")
  })
  close()
  scratch.cleanup(control)
}

pub fn cancelling_an_editor_servers_call_cancels_it_on_the_server_test() -> Nil {
  let control = scratch.directory("albedo-mcp-call-")
  let frames = process.new_subject()
  let #(route, close) = editor_route(control, frames)
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(answered, route("editor_mcp.call", echo_args("endless", "k1")))
  })
  let assert Ok(#("caller", "mcp_progress", _)) =
    process.receive(frames, 10_000)
  let cancel =
    json.object([
      #("name", json.string("fake/echo")),
      #("progress", json.string("k1")),
    ])
  assert route("editor_mcp.cancel", cancel) == Ok(json.bool(True))
  let assert Ok(Error(_)) = process.receive(answered, 5000)
  await(
    fn() { list.contains(seen(control), "notifications/cancelled") },
    "the cancelled call was not cancelled on the server",
    10_000,
  )
  close()
  scratch.cleanup(control)
}

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

//// The browser view service: which browsers a session registered, and the
//// WebSocket relay that streams one into the web client
//// (robot-docs/browser-view.md).
////
//// The relay is a validated pipe. `python/runtime/services/albedo_browser_view.py` speaks to
//// the browser over CDP and to the daemon over a 4-byte-framed stdio port:
//// a helper packet's first byte is 0x00 for a UTF-8 JSON text frame or 0x01
//// for a binary frame, and the daemon forwards client text commands verbatim
//// once they are a JSON object of one of the commands the view takes.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_browser/registry
import albedo_ext_browser/rpc
import albedo_ports
import albedo_sdk/extension
import albedo_sdk/helper
import albedo_sdk/http_api as api
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/http.{Get}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

/// Client commands only a person's hand sends. The view sends `ack`, `ping`,
/// `resize` and `target` on its own (frames, keepalives, layout, following a
/// tab), so those and an open view do not keep an idle spawned browser open.
const input_commands = ["mouse", "key", "text", "navigate", "history", "reload"]

/// How often a viewer's input reaches the registry, at most.
const touch_interval_ms = 1000

/// The largest client command the relay forwards.
const command_limit = 65_536

/// The keepalive interval, as the terminal attachment uses.
const tick_ms = 15_000

/// Where the relay reads a browser's endpoint from: the SDK starts a helper
/// with its script and its environment, never extra arguments.
const endpoint_variable = "ALBEDO_BROWSER_VIEW_ENDPOINT"

/// The helper script, beside the kernel's own in the daemon's Python tree.
const helper_script = "runtime/services/albedo_browser_view.py"

pub fn service(registry: registry.Registry) -> extension.Service {
  extension.Service(
    admission: fn(_, _) { extension.Admission(extension.DaemonToken, 65_536) },
    handle: fn(daemon, path, req, live) {
      handle(registry, daemon, path, req, live)
    },
  )
}

/// What a client may send: every command the view maps onto CDP, and nothing
/// else, so the helper never takes arbitrary protocol traffic.
const client_commands = [
  "ack", "resize", "target", "mouse", "key", "text", "navigate", "history",
  "reload", "ping",
]

fn admission_ok(method: http.Method) -> Bool {
  case method {
    Get -> True
    _ -> False
  }
}

fn handle(
  registry: registry.Registry,
  _daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case admission_ok(req.method), path {
    True, ["sessions"] -> list_sessions(registry)
    True, ["sessions", session] -> list_browsers(registry, session)
    True, ["view", session, browser] -> view(registry, session, browser, live)
    False, ["sessions"] | False, ["sessions", _] | False, ["view", _, _] ->
      method_refused()
    _, _ -> not_found()
  }
}

fn not_found() -> response.Response(mist.ResponseData) {
  api.fail(api.Failure(404, "not_found", "no such browser view"))
}

fn method_refused() -> response.Response(mist.ResponseData) {
  api.method_not_allowed([Get], "method not allowed")
}

fn list_sessions(
  registry: registry.Registry,
) -> response.Response(mist.ResponseData) {
  api.reply(
    200,
    json.object([
      #("sessions", json.array(registry.sessions(registry), json.string)),
    ]),
  )
}

fn list_browsers(
  registry: registry.Registry,
  session: String,
) -> response.Response(mist.ResponseData) {
  case rpc.safe_identifier(session) {
    False -> not_found()
    True ->
      api.reply(
        200,
        json.object([
          #(
            "browsers",
            json.array(registry.browsers(registry, session), fn(item) {
              json.object([
                #("id", json.string(item.id)),
                #("owned", json.bool(item.owned)),
                #("registered_at", json.int(item.registered_at)),
              ])
            }),
          ),
        ]),
      )
  }
}

fn view(
  registry: registry.Registry,
  session: String,
  browser: String,
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case rpc.safe_identifier(session) && rpc.safe_identifier(browser) {
    False -> not_found()
    True ->
      case registry.endpoint(registry, session, browser) {
        Ok(endpoint) ->
          mist.websocket(
            live,
            attach(registry, session, browser, endpoint),
            init,
            close,
          )
        Error(Nil) -> not_found()
      }
  }
}

/// What reaches the WebSocket process besides client frames.
pub type Event {
  Open
  PortData(BitArray)
  PortExited(Int)
  Tick
  Ignored
}

type State {
  State(
    registry: Option(registry.Registry),
    session: String,
    browser: String,
    endpoint: String,
    subject: Subject(Event),
    port: Option(Port),
    /// When this viewer's input last reached the registry, monotonic ms.
    touched: Option(Int),
  )
}

fn init(
  _connection: mist.WebsocketConnection,
) -> #(State, Option(process.Selector(Event))) {
  let startup = process.new_subject()
  let subject = process.new_subject()
  let _timer = albedo_clock.send_after(subject, tick_ms, Tick)
  process.send(startup, Open)
  #(
    State(
      registry: None,
      session: "",
      browser: "",
      endpoint: "",
      subject:,
      port: None,
      touched: None,
    ),
    Some(process.new_selector() |> process.select(startup)),
  )
}

fn close(state: State) -> Nil {
  case state.port {
    Some(port) -> albedo_ports.close(port)
    None -> Nil
  }
}

fn attach(
  registry: registry.Registry,
  session: String,
  browser: String,
  endpoint: String,
) -> fn(State, mist.WebsocketMessage(Event), mist.WebsocketConnection) ->
  mist.Next(State, Event) {
  fn(state, message, connection) {
    handle_message(
      State(..state, registry: Some(registry), session:, browser:, endpoint:),
      message,
      connection,
    )
  }
}

fn send_json(
  connection: mist.WebsocketConnection,
  payload: json.Json,
) -> Result(Nil, Nil) {
  mist.send_text_frame(connection, json.to_string(payload))
  |> result.replace_error(Nil)
}

fn send_error(
  connection: mist.WebsocketConnection,
  detail: String,
) -> Result(Nil, Nil) {
  send_json(
    connection,
    json.object([
      #("type", json.string("error")),
      #("detail", json.string(detail)),
    ]),
  )
}

fn send_closed(
  connection: mist.WebsocketConnection,
  detail: String,
) -> Result(Nil, Nil) {
  send_json(
    connection,
    json.object([
      #("type", json.string("closed")),
      #("detail", json.string(detail)),
    ]),
  )
}

fn handle_message(
  state: State,
  message: mist.WebsocketMessage(Event),
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case message {
    mist.Custom(Open) -> open(state, connection)
    mist.Custom(PortData(bytes)) -> forward(state, bytes, connection)
    mist.Custom(PortExited(status)) -> {
      // A helper that ends without reporting the browser gone (a fault, or a
      // status from an older helper) leaves the registration for the next
      // viewer to try again.
      let _sent = send_closed(connection, exit_detail(status))
      mist.stop()
    }
    mist.Custom(Ignored) -> mist.continue(state)
    mist.Custom(Tick) -> {
      let _timer = albedo_clock.send_after(state.subject, tick_ms, Tick)
      case
        send_json(connection, json.object([#("type", json.string("pong"))]))
      {
        Ok(Nil) -> mist.continue(state)
        Error(Nil) -> mist.stop()
      }
    }
    mist.Text(text) -> handle_client_text(state, text, connection)
    // The view takes no binary client frames; a frame from a newer client
    // than this daemon is ignored rather than misread as a command.
    mist.Binary(_) -> mist.continue(state)
    mist.Closed | mist.Shutdown -> {
      case state.port {
        Some(port) -> albedo_ports.close(port)
        None -> Nil
      }
      mist.stop()
    }
  }
}

fn exit_detail(status: Int) -> String {
  "the browser view ended: " <> albedo_ports.describe_exit(status)
}

fn handle_client_text(
  state: State,
  text: String,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case client_command(text) {
    Ok(kind) -> {
      case state.port {
        Some(port) -> albedo_ports.command(port, bit_array.from_string(text))
        None -> Nil
      }
      case list.contains(input_commands, kind) {
        True -> mist.continue(touch(state))
        False -> mist.continue(state)
      }
    }
    Error(detail) -> {
      let _sent = send_error(connection, detail)
      mist.continue(state)
    }
  }
}

fn open(
  state: State,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case open_helper(state.endpoint) {
    Ok(port) -> {
      let selector =
        process.new_selector()
        |> process.select(state.subject)
        |> albedo_ports.select(port, port_event)
      mist.continue(State(..state, port: Some(port)))
      |> mist.with_selector(selector)
    }
    Error(detail) -> {
      // The helper could not start: a daemon fault, not a sign the browser
      // ended, so the registration stays.
      let _sent_error = send_error(connection, detail)
      let _sent_closed = send_closed(connection, detail)
      mist.stop()
    }
  }
}

fn port_event(event: albedo_ports.Event) -> Event {
  case event {
    albedo_ports.Data(bytes) -> PortData(bytes)
    albedo_ports.Exited(status) -> PortExited(status)
    _ -> Ignored
  }
}

fn open_helper(endpoint: String) -> Result(Port, String) {
  helper.open(
    script: helper_script,
    label: "browser-view",
    environment: [#(endpoint_variable, endpoint)],
    settings: [albedo_ports.Packet(4)],
  )
}

fn forward(
  state: State,
  packet: BitArray,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case packet {
    // The browser itself is gone: drop the registration before the client
    // hears of it, so a viewer that looks again finds nothing to retry.
    <<0x02, detail:bits>> -> {
      case state.registry {
        Some(registry) ->
          registry.unregister(registry, state.session, state.browser)
        None -> Nil
      }
      let detail =
        bit_array.to_string(detail) |> result.unwrap("the browser closed")
      let _sent = send_closed(connection, detail)
      mist.stop()
    }
    _ -> {
      let sent = case packet {
        <<0x00, payload:bits>> ->
          case bit_array.to_string(payload) {
            Ok(text) -> mist.send_text_frame(connection, text)
            Error(_) -> Ok(Nil)
          }
        <<0x01, payload:bits>> -> mist.send_binary_frame(connection, payload)
        _ -> Ok(Nil)
      }
      case sent {
        Ok(Nil) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    }
  }
}

/// A client command is forwarded verbatim when it is a JSON object whose
/// `type` is one of `client_commands`.
fn kind_decoder() -> decode.Decoder(String) {
  use kind <- decode.field("type", decode.string)
  decode.success(kind)
}

/// Stamps a person's input in the registry, at most once per
/// `touch_interval_ms`, since a dragged mouse sends many commands a second.
fn touch(state: State) -> State {
  let now = albedo_clock.monotonic_ms()
  case state.registry, state.touched {
    Some(_), Some(at) if now - at < touch_interval_ms -> state
    Some(registry), _ -> {
      registry.touch(registry, state.session, state.browser, now)
      State(..state, touched: Some(now))
    }
    None, _ -> state
  }
}

fn client_command(text: String) -> Result(String, String) {
  use <- bool.guard(
    when: string.code_unit_size(text) > command_limit,
    return: Error("a browser command is at most 64 KiB"),
  )
  case json.parse(text, kind_decoder()) {
    Ok(kind) ->
      case list.contains(client_commands, kind) {
        True -> Ok(kind)
        // Enough of an unknown name to tell a client what it sent.
        False ->
          Error("unsupported browser command: " <> scalars.take(kind, 32))
      }
    Error(_) -> Error("a browser command is a JSON object with a type")
  }
}

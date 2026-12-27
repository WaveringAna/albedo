//// Interactive pseudo-terminal WebSocket attachment and lifecycle routes.

import albedo/http/http_api
import albedo/records/commands/terminals
import albedo/runtime
import albedo/session/registry.{type Message}
import albedo_clock
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/storage
import albedo_wire/terminals as wire_terminals
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

const command_limit = 65_536

pub type Event {
  Terminal(terminals.Event)
  Open(cols: Int, rows: Int, restart: Bool)
  Tick
}

type State {
  State(
    id: String,
    cwd: String,
    shell: String,
    subject: Subject(Event),
    owner: Pid,
  )
}

type Command {
  Ping
  Input(String)
  Resize(Int, Int)
  Signal(Int)
  Restart(Int, Int)
}

fn valid_id(id: String) -> Result(String, sdk_http_api.Failure) {
  let size = string.code_unit_size(id)
  case size >= 1 && size <= 128 && !string.contains(id, "/") {
    True -> Ok(id)
    False -> Error(sdk_http_api.invalid("terminal id must be 1 to 128 bytes"))
  }
}

fn int_param(
  parameters: List(#(String, String)),
  name: String,
  default: Int,
  low: Int,
  high: Int,
) -> Result(Int, sdk_http_api.Failure) {
  case list.key_find(parameters, name) {
    Error(_) -> Ok(default)
    Ok(raw) ->
      case int.parse(raw) {
        Ok(value) if value >= low && value <= high -> Ok(value)
        _ -> Error(sdk_http_api.invalid(name <> " is out of range"))
      }
  }
}

fn resolve_cwd(
  registry: Subject(Message),
  parameters: List(#(String, String)),
) -> String {
  case list.key_find(parameters, "cwd") {
    Ok(cwd) if cwd != "" -> cwd
    _ ->
      case list.key_find(parameters, "session_id") {
        Ok(session_id) if session_id != "" ->
          case registry.host(registry) {
            Ok(host) ->
              case history.get(storage.host(runtime.ledger(host)), session_id) {
                Ok(info) -> info.cwd
                Error(_) -> ""
              }
            Error(_) -> ""
          }
        _ -> ""
      }
  }
}

fn require_websocket_upgrade(
  req: request.Request(BitArray),
) -> Result(Nil, sdk_http_api.Failure) {
  case
    request.get_header(req, "upgrade"),
    request.get_header(req, "sec-websocket-key")
  {
    Ok(upgrade), Ok(key) ->
      case string.lowercase(string.trim(upgrade)) == "websocket" && key != "" {
        True -> Ok(Nil)
        False -> Error(sdk_http_api.invalid("websocket upgrade required"))
      }
    _, _ -> Error(sdk_http_api.invalid("websocket upgrade required"))
  }
}

pub fn attach(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let prepared = {
    use id <- result.try(valid_id(id))
    use parameters <- result.try(
      sdk_http_api.parameters(req, [
        "cwd",
        "session_id",
        "cols",
        "rows",
        "restart",
        "shell",
      ]),
    )
    use cols <- result.try(int_param(parameters, "cols", 80, 2, 500))
    use rows <- result.try(int_param(parameters, "rows", 24, 1, 200))
    use _ <- result.try(require_websocket_upgrade(req))
    let restart = case list.key_find(parameters, "restart") {
      Ok("1") | Ok("true") -> True
      _ -> False
    }
    let cwd = resolve_cwd(registry, parameters)
    let shell = list.key_find(parameters, "shell") |> result.unwrap("")
    Ok(#(id, cwd, shell, cols, rows, restart))
  }
  case prepared {
    Error(failure) -> sdk_http_api.fail(failure)
    Ok(#(id, cwd, shell, cols, rows, restart)) ->
      mist.websocket(
        live,
        handle,
        // Mist gives on_init 500 ms. Starting a terminal waits for its PTY
        // helper, which a loaded host can take seconds to launch, so the
        // attach runs from the first message instead.
        fn(_) {
          let startup = process.new_subject()
          let subject = process.new_subject()
          let _timer = albedo_clock.send_after(subject, 15_000, Tick)
          process.send(startup, Open(cols, rows, restart))
          #(
            State(id, cwd, shell, subject, process.self()),
            Some(process.new_selector() |> process.select(startup)),
          )
        },
        fn(state) { terminals.detach(state.id, state.owner) },
      )
  }
}

pub fn delete(
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use id <- result.try(valid_id(id))
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    terminals.close(id)
    Ok(sdk_http_api.reply(
      200,
      wire_terminals.encode_terminal_close(wire_terminals.TerminalClose(
        closed: id,
      )),
    ))
  }
  http_api.answer(outcome)
}

fn send_json(
  connection: mist.WebsocketConnection,
  payload: json.Json,
) -> Result(Nil, Nil) {
  mist.send_text_frame(connection, json.to_string(payload))
  |> result.replace_error(Nil)
}

fn send_ready(
  connection: mist.WebsocketConnection,
  ready: terminals.Ready,
) -> Result(Nil, Nil) {
  let state_label = case ready.running {
    True -> "running"
    False -> "exited"
  }
  use _ <- result.try(send_json(
    connection,
    json.object([
      #("type", json.string("ready")),
      #("id", json.string(ready.id)),
      #("cwd", json.string(ready.cwd)),
      #("shell", json.string(ready.shell)),
      #("cols", json.int(ready.cols)),
      #("rows", json.int(ready.rows)),
      #("state", json.string(state_label)),
      #("exit_code", json.nullable(ready.exit_code, json.int)),
      #("history", json.int(bit_array.byte_size(ready.history))),
    ]),
  ))
  use _ <- result.try(case bit_array.byte_size(ready.history) > 0 {
    True ->
      mist.send_binary_frame(connection, ready.history)
      |> result.replace_error(Nil)
    False -> Ok(Nil)
  })
  case ready.running, ready.exit_code {
    False, Some(code) ->
      send_json(
        connection,
        json.object([
          #("type", json.string("exit")),
          #("exit_code", json.int(code)),
        ]),
      )
    _, _ -> Ok(Nil)
  }
}

fn parse_signal(name: String) -> Option(Int) {
  case name {
    "SIGHUP" | "HUP" -> Some(1)
    "SIGINT" | "INT" -> Some(2)
    "SIGQUIT" | "QUIT" -> Some(3)
    "SIGKILL" | "KILL" -> Some(9)
    "SIGTERM" | "TERM" -> Some(15)
    _ -> None
  }
}

fn command_decoder() -> decode.Decoder(Command) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "ping" -> sdk_http_api.object(["type"], decode.success(Ping))
    "input" ->
      sdk_http_api.object(["type", "data"], {
        use data <- decode.field("data", decode.string)
        decode.success(Input(data))
      })
    "resize" ->
      sdk_http_api.object(["type", "cols", "rows"], {
        use cols <- decode.field("cols", decode.int)
        use rows <- decode.field("rows", decode.int)
        decode.success(Resize(cols, rows))
      })
    "signal" ->
      sdk_http_api.object(["type", "signal"], {
        use sig_name <- decode.field("signal", decode.string)
        case parse_signal(sig_name) {
          Some(sig) -> decode.success(Signal(sig))
          None -> decode.failure(Ping, "supported signal")
        }
      })
    "restart" ->
      sdk_http_api.object(["type", "cols", "rows"], {
        use cols <- decode.optional_field("cols", 80, decode.int)
        use rows <- decode.optional_field("rows", 24, decode.int)
        decode.success(Restart(cols, rows))
      })
    _ -> decode.failure(Ping, "terminal command")
  }
}

fn parse_command(text: String) -> Result(Command, sdk_http_api.Failure) {
  use <- bool.guard(
    when: string.code_unit_size(text) > command_limit,
    return: Error(sdk_http_api.invalid("terminal command exceeds 64 KiB")),
  )
  sdk_http_api.decode_json(
    bit_array.from_string(text),
    ["type", "data", "cols", "rows", "signal"],
    command_decoder(),
  )
}

fn handle(
  state: State,
  message: mist.WebsocketMessage(Event),
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case message {
    mist.Custom(Open(cols, rows, restart)) ->
      open_terminal(state, cols, rows, restart, connection)
    mist.Custom(Terminal(terminals.TerminalOutput(bytes))) ->
      continue_or_stop(mist.send_binary_frame(connection, bytes), state)
    mist.Custom(Terminal(terminals.TerminalExited(code))) ->
      continue_or_stop(
        send_json(
          connection,
          json.object([
            #("type", json.string("exit")),
            #("exit_code", json.int(code)),
          ]),
        ),
        state,
      )
    mist.Custom(Terminal(terminals.TerminalClosed)) -> {
      let _sent =
        send_json(connection, json.object([#("type", json.string("closed"))]))
      mist.stop()
    }
    mist.Custom(Tick) -> {
      let _timer = albedo_clock.send_after(state.subject, 15_000, Tick)
      continue_or_stop(
        send_json(connection, json.object([#("type", json.string("pong"))])),
        state,
      )
    }
    mist.Binary(bytes) -> {
      terminals.input(state.id, bytes)
      mist.continue(state)
    }
    mist.Text(text) -> handle_text(state, text, connection)
    mist.Closed | mist.Shutdown -> mist.stop()
  }
}

fn continue_or_stop(
  sent: Result(a, b),
  state: State,
) -> mist.Next(State, Event) {
  case sent {
    Ok(_) -> mist.continue(state)
    Error(_) -> mist.stop()
  }
}

fn open_terminal(
  state: State,
  cols: Int,
  rows: Int,
  restart: Bool,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  let outcome =
    terminals.attach(
      state.id,
      state.cwd,
      state.shell,
      cols,
      rows,
      restart,
      fn(event) { process.send(state.subject, Terminal(event)) },
    )
  case outcome {
    Ok(ready) ->
      case send_ready(connection, ready) {
        Ok(_) ->
          mist.continue(State(..state, cwd: ready.cwd, shell: ready.shell))
          |> mist.with_selector(
            process.new_selector() |> process.select(state.subject),
          )
        Error(_) -> mist.stop()
      }
    Error(detail) -> {
      let _sent =
        send_json(
          connection,
          json.object([
            #("type", json.string("error")),
            #("detail", json.string(detail)),
          ]),
        )
      mist.stop()
    }
  }
}

fn handle_text(
  state: State,
  text: String,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case parse_command(text) {
    Ok(Ping) ->
      case
        send_json(connection, json.object([#("type", json.string("pong"))]))
      {
        Ok(_) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    Ok(Input(data)) -> {
      terminals.input(state.id, bit_array.from_string(data))
      mist.continue(state)
    }
    Ok(Resize(cols, rows)) -> {
      terminals.resize(state.id, cols, rows)
      mist.continue(state)
    }
    Ok(Signal(sig)) -> {
      terminals.signal(state.id, sig)
      mist.continue(state)
    }
    Ok(Restart(cols, rows)) -> handle_restart(state, cols, rows, connection)
    Error(failure) -> {
      let _sent =
        send_json(
          connection,
          json.object([
            #("type", json.string("error")),
            #("detail", json.string(failure.detail)),
          ]),
        )
      mist.continue(state)
    }
  }
}

fn handle_restart(
  state: State,
  cols: Int,
  rows: Int,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  let outcome =
    terminals.attach(
      state.id,
      state.cwd,
      state.shell,
      cols,
      rows,
      True,
      fn(event) { process.send(state.subject, Terminal(event)) },
    )
  case outcome {
    Ok(ready) ->
      case send_ready(connection, ready) {
        Ok(_) ->
          mist.continue(State(..state, cwd: ready.cwd, shell: ready.shell))
        Error(_) -> mist.stop()
      }
    Error(detail) -> {
      let _sent =
        send_json(
          connection,
          json.object([
            #("type", json.string("error")),
            #("detail", json.string(detail)),
          ]),
        )
      mist.continue(state)
    }
  }
}

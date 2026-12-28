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
import albedo_wire/unreferenced as wire
import albedo_wire_params as params
import gleam/bit_array
import gleam/bool
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{Some}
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

fn valid_id(id: String) -> Result(String, sdk_http_api.Failure) {
  let size = string.code_unit_size(id)
  case size >= 1 && size <= 128 && !string.contains(id, "/") {
    True -> Ok(id)
    False -> Error(sdk_http_api.invalid("terminal id must be 1 to 128 bytes"))
  }
}

fn resolve_cwd(
  registry: Subject(Message),
  query: params.AttachTerminalQuery,
) -> String {
  case query.cwd {
    Some(cwd) if cwd != "" -> cwd
    _ ->
      case query.session_id {
        Some(session_id) ->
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
    use query <- result.try(
      sdk_http_api.decode_query_request(req, fn(pairs) {
        // Older clients also spell the restart flag as 1.
        list.map(pairs, fn(pair) {
          case pair {
            #("restart", "1") -> #("restart", "true")
            _ -> pair
          }
        })
        |> params.decode_attach_terminal_query
      }),
    )
    use _ <- result.try(require_websocket_upgrade(req))
    let cols = option.unwrap(query.cols, 80)
    let rows = option.unwrap(query.rows, 24)
    let restart = option.unwrap(query.restart, False)
    let cwd = resolve_cwd(registry, query)
    let shell = option.unwrap(query.shell, "")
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

pub fn delete(id: String) -> response.Response(mist.ResponseData) {
  let outcome = {
    use id <- result.try(valid_id(id))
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

fn signal_number(signal: wire.TerminalCommandSignalSignal) -> Int {
  case signal {
    wire.TerminalCommandSignalSignalSIGHUP
    | wire.TerminalCommandSignalSignalHUP -> 1
    wire.TerminalCommandSignalSignalSIGINT
    | wire.TerminalCommandSignalSignalINT -> 2
    wire.TerminalCommandSignalSignalSIGQUIT
    | wire.TerminalCommandSignalSignalQUIT -> 3
    wire.TerminalCommandSignalSignalSIGKILL
    | wire.TerminalCommandSignalSignalKILL -> 9
    wire.TerminalCommandSignalSignalSIGTERM
    | wire.TerminalCommandSignalSignalTERM -> 15
  }
}

/// The command a text frame names, or the refusal to send back for it.
/// Internal: public for terminal_command_test.
@internal
pub fn parse_command(
  text: String,
) -> Result(wire.TerminalCommand, sdk_http_api.Failure) {
  use <- bool.guard(
    when: string.code_unit_size(text) > command_limit,
    return: Error(sdk_http_api.invalid("terminal command exceeds 64 KiB")),
  )
  sdk_http_api.json_value(text, wire.terminal_command_decoder())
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
    Ok(wire.TerminalCommandPing) ->
      case
        send_json(connection, json.object([#("type", json.string("pong"))]))
      {
        Ok(_) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    Ok(wire.TerminalCommandInput(data:)) -> {
      terminals.input(state.id, bit_array.from_string(data))
      mist.continue(state)
    }
    Ok(wire.TerminalCommandResize(cols:, rows:)) -> {
      terminals.resize(state.id, cols, rows)
      mist.continue(state)
    }
    Ok(wire.TerminalCommandSignal(signal:)) -> {
      terminals.signal(state.id, signal_number(signal))
      mist.continue(state)
    }
    Ok(wire.TerminalCommandRestart(cols:, rows:)) ->
      handle_restart(
        state,
        option.unwrap(cols, 80),
        option.unwrap(rows, 24),
        connection,
      )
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

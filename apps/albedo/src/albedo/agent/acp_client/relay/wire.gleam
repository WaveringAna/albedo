import albedo/agent/acp_client/agent_file
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/wire
import albedo_bytes/term
import albedo_json
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None}
import gleam/result

pub type Effect {
  Greeting
  Open(main: Bool)
  SettingMode(main: Bool, opened: Dynamic)
  Close(session: String)
  Ordinary
}

pub type Message {
  Call(id: Int, method: String, params: Json, effect: Effect)
  Cancel(session: String)
  Answer(id: jsonrpc.Id, result: Result(Json, Nil))
  Callback(id: Int, body: String)
}

pub fn message(
  cwd: String,
  url: String,
  sessions: List(String),
) -> decode.Decoder(Message) {
  use method <- decode.optional_field("method", "", decode.string)
  case method {
    "" -> decode.one_of(callback(), [answer()])
    "initialize" -> call(method, wire.initialize("1"), Greeting)
    "session/new" -> {
      use params <- decode.field("params", decode.dynamic)
      let system =
        decode.run(
          params,
          decode.at(
            ["_meta", "antigravity", "systemPrompt", "append"],
            decode.string,
          ),
        )
        |> option.from_result
      case
        decode.run(params, decode.at(["mcpServers"], decode.list(decode.bool)))
      {
        Ok([]) -> call(method, wire.new_session(cwd, [], system), Open(False))
        Ok([True]) ->
          call(
            method,
            wire.new_session(
              cwd,
              [wire.HttpMcp(agent_file.server, url, [])],
              system,
            ),
            Open(True),
          )
        _ -> invalid()
      }
    }
    _ -> {
      use session <- decode.then(decode.at(
        ["params", "sessionId"],
        decode.string,
      ))
      use <- bool.lazy_guard(!list.contains(sessions, session), invalid)
      case method {
        "session/cancel" -> decode.success(Cancel(session))
        "session/close" ->
          call(method, wire.close_session(session), Close(session))
        "session/prompt" | "_session/steering" -> {
          use prompt <- decode.then(decode.at(
            ["params", "prompt"],
            decode.list(block()),
          ))
          call(method, wire.prompt(session, prompt), Ordinary)
        }
        "session/set_config_option" -> setting(method, session)
        _ -> invalid()
      }
    }
  }
}

fn setting(method: String, session: String) -> decode.Decoder(Message) {
  use key <- decode.then(decode.at(["params", "configId"], decode.string))
  use value <- decode.then(decode.at(["params", "value"], decode.string))
  case key {
    "model" | "thinking" | "thought_level" ->
      call(method, wire.set_option(session, key, value), Ordinary)
    _ -> invalid()
  }
}

fn invalid() -> decode.Decoder(Message) {
  decode.failure(Cancel(""), "a supported ACP request")
}

fn call(
  method: String,
  params: Json,
  effect: Effect,
) -> decode.Decoder(Message) {
  use id <- decode.field("id", decode.int)
  decode.success(Call(id, method, params, effect))
}

fn callback() -> decode.Decoder(Message) {
  use id <- decode.field("mcp", decode.int)
  use body <- decode.field("body", decode.string)
  decode.success(Callback(id, body))
}

fn answer() -> decode.Decoder(Message) {
  use id <- decode.field(
    "id",
    decode.one_of(decode.map(decode.int, jsonrpc.NumberId), [
      decode.map(decode.string, jsonrpc.TextId),
    ]),
  )
  let selected = decode.at(["result", "outcome", "optionId"], decode.string)
  let outcome = decode.at(["result", "outcome", "outcome"], decode.string)
  use value <- decode.then(
    decode.one_of(decode.map(outcome, option.Some), [decode.success(None)]),
  )
  case value {
    option.Some("selected") ->
      decode.map(selected, fn(choice) { Answer(id, Ok(wire.selected(choice))) })
    option.Some("cancelled") -> decode.success(Answer(id, Ok(wire.cancelled())))
    _ -> decode.success(Answer(id, Error(Nil)))
  }
}

fn block() -> decode.Decoder(wire.Block) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" -> decode.at(["text"], decode.string) |> decode.map(wire.Text)
    "image" | "audio" -> {
      use mime <- decode.field("mimeType", decode.string)
      use data <- decode.field("data", decode.string)
      decode.success(case kind {
        "audio" -> wire.Audio(mime, data)
        _ -> wire.Image(mime, data)
      })
    }
    "resource" -> decode.at(["resource"], embedded())
    _ -> decode.failure(wire.Text(""), "an inline prompt block")
  }
}

fn embedded() -> decode.Decoder(wire.Block) {
  use uri <- decode.field("uri", decode.string)
  use mime <- decode.field("mimeType", decode.string)
  use data <- decode.field("blob", decode.string)
  let invalid = decode.failure(wire.Text(""), "an inline resource")
  case uri {
    "file:///clip." <> suffix -> {
      use <- bool.guard(!list.contains(["mp4", "webm"], suffix), invalid)
      decode.success(wire.Embedded("clip." <> suffix, mime, data))
    }
    _ -> invalid
  }
}

fn fields(value: Dynamic) -> dict.Dict(String, Dynamic) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.unwrap(dict.new())
}

pub fn configured(opened: Dynamic, result: Dynamic) -> Dynamic {
  case dict.get(fields(result), "configOptions") {
    Ok(options) ->
      dict.insert(fields(opened), "configOptions", options) |> term.to_dynamic
    Error(_) -> opened
  }
}

/// a proxy key must not open another user's conversation by id
pub fn greeting(response: Dynamic) -> Json {
  let greeting = fields(response) |> dict.delete("authMethods")
  let capabilities =
    dict.get(greeting, "agentCapabilities")
    |> result.map(fields)
    |> result.unwrap(dict.new())
  let sessions =
    dict.get(capabilities, "sessionCapabilities")
    |> result.map(fields)
    |> result.unwrap(dict.new())
    |> dict.take(["close"])
  let capabilities =
    capabilities
    |> dict.delete("loadSession")
    |> dict.insert("sessionCapabilities", term.to_dynamic(sessions))
  greeting
  |> dict.insert("agentCapabilities", term.to_dynamic(capabilities))
  |> term.to_dynamic
  |> albedo_json.to_json
}

import albedo_bytes/term
import albedo_json
import albedo_sdk/local_agent
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

pub type Effect {
  Greeting
  Open(python: Bool)
  Prompt(session: String, steering: Bool)
  Set(session: String, option: String, value: String)
  Close(session: String)
}

pub type Message {
  Call(id: Int, effect: Effect, params: Dynamic)
  Cancel(session: String)
  Answer(id: local_agent.Id, choice: local_agent.Choice)
  Callback(id: Int, body: String)
}

pub fn message(sessions: List(String)) -> decode.Decoder(Message) {
  use method <- decode.optional_field("method", "", decode.string)
  case method {
    "" -> decode.one_of(callback(), [answer()])
    "initialize" -> call(dynamic.nil(), Greeting)
    "session/new" -> {
      // The editor's helper lists whether its albedo had an MCP server.
      use params <- decode.field("params", decode.dynamic)
      case
        decode.run(params, decode.at(["mcpServers"], decode.list(decode.bool)))
      {
        Ok([]) -> call(params, Open(False))
        Ok([True]) -> call(params, Open(True))
        _ -> invalid("session/new names no MCP server list")
      }
    }
    _ -> {
      use session <- decode.then(decode.at(
        ["params", "sessionId"],
        decode.string,
      ))
      use <- bool.lazy_guard(!list.contains(sessions, session), fn() {
        invalid("no conversation " <> session <> " is open")
      })
      case method {
        "session/cancel" -> decode.success(Cancel(session))
        "session/close" -> call(dynamic.nil(), Close(session))
        "session/prompt" | "_session/steering" -> {
          use params <- decode.field("params", decode.dynamic)
          call(params, Prompt(session, method == "_session/steering"))
        }
        "session/set_config_option" -> setting(session)
        _ -> invalid("unsupported method " <> method)
      }
    }
  }
}

fn setting(session: String) -> decode.Decoder(Message) {
  use key <- decode.then(decode.at(["params", "configId"], decode.string))
  use value <- decode.then(decode.at(["params", "value"], decode.string))
  case key {
    "model" | "thinking" | "thought_level" ->
      call(dynamic.nil(), Set(session, key, value))
    _ -> invalid("unsupported setting " <> key)
  }
}

fn invalid(reason: String) -> decode.Decoder(Message) {
  decode.failure(Cancel(""), reason)
}

fn call(params: Dynamic, effect: Effect) -> decode.Decoder(Message) {
  use id <- decode.field("id", decode.int)
  decode.success(Call(id, effect, params))
}

fn callback() -> decode.Decoder(Message) {
  use id <- decode.field("mcp", decode.int)
  use body <- decode.field("body", decode.string)
  decode.success(Callback(id, body))
}

fn answer() -> decode.Decoder(Message) {
  use id <- decode.field(
    "id",
    decode.one_of(decode.map(decode.int, local_agent.NumberId), [
      decode.map(decode.string, local_agent.TextId),
    ]),
  )
  let selected = decode.at(["result", "outcome", "optionId"], decode.string)
  let outcome = decode.at(["result", "outcome", "outcome"], decode.string)
  use value <- decode.then(
    decode.one_of(decode.map(outcome, option.Some), [decode.success(None)]),
  )
  case value {
    Some("selected") ->
      decode.map(selected, fn(choice) { Answer(id, local_agent.Chosen(choice)) })
    Some("cancelled") -> decode.success(Answer(id, local_agent.Cancelled))
    _ -> decode.success(Answer(id, local_agent.NotSupported))
  }
}

fn fields(value: Dynamic) -> dict.Dict(String, Dynamic) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.unwrap(dict.new())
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

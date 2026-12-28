//// The commands a client sends on the event socket (`GET /events`), parsed
//// before any follow opens. docs/http-streams.md describes the protocol.

import albedo_sdk/http_api as sdk_http_api
import albedo_wire/unreferenced as wire
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option}
import gleam/result
import gleam/string

/// The largest command the socket reads, in bytes.
pub const command_limit = 4096

pub type Target {
  SessionTarget(
    id: String,
    tail: Int,
    generation: Option(String),
    sequence: Option(Int),
  )
  CollectionTarget
}

pub type Command {
  Ping
  Stop(String)
  Subscribe(String, Target)
}

/// The command `text` names, or the refusal to send back for it.
pub fn parse(text: String) -> Result(Command, sdk_http_api.Failure) {
  use <- bool.guard(
    when: string.code_unit_size(text) > command_limit,
    return: Error(sdk_http_api.invalid("event command exceeds 4096 bytes")),
  )
  use command <- result.map(sdk_http_api.json_value(
    text,
    wire.event_command_decoder(),
  ))
  case command {
    wire.EventCommandPing -> Ping
    wire.EventCommandStop(key:) -> Stop(key)
    wire.EventCommandSessions(key:) -> Subscribe(key, CollectionTarget)
    wire.EventCommandSession(
      key:,
      session_id:,
      tail:,
      after_generation:,
      after_seq:,
    ) ->
      Subscribe(
        key,
        SessionTarget(
          session_id,
          option.unwrap(tail, 100),
          after_generation,
          after_seq,
        ),
      )
  }
}

/// The key to report a refused command under: its `key` when that is a
/// string of at most 128 bytes, otherwise empty, so a malformed command
/// cannot make an oversized error frame.
pub fn error_key(text: String) -> String {
  // A malformed command must not be able to make an oversized error frame.
  let text = case string.code_unit_size(text) <= command_limit {
    True -> text
    False -> ""
  }
  case json.parse(text, decode.field("key", decode.string, decode.success)) {
    Ok(key) ->
      case string.code_unit_size(key) <= 128 {
        True -> key
        False -> ""
      }
    Error(_) -> ""
  }
}

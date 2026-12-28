//// Anthropic Messages failures, `{"type": "error", "error": {"type",
//// "message"}}`, read once into `types.Refused`. Claude, the Anthropic API,
//// Bedrock's Messages route and gateways that speak Messages share them.

import albedo_model.{type Error, type Refusal} as types
import albedo_model/refusal
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// An HTTP failure with an Anthropic error body.
pub fn http(status: Int, body: String) -> Error {
  let said = refusal.parse_said(body)
  types.Refused(
    refusal.named(status, classify(said)),
    Some(status),
    option.unwrap(said.message, body),
  )
}

/// A stream's `error` event.
pub fn event(value: Dynamic) -> Error {
  let said = refusal.event_said(value)
  types.Refused(
    option.unwrap(classify(said), types.Failed),
    None,
    option.unwrap(said.message, "Anthropic stream error"),
  )
}

fn classify(said: refusal.Said) -> Option(Refusal) {
  let classified = reason(said.names)
  case classified {
    Some(types.Rejected) | None ->
      case too_long(said.message) {
        True -> Some(types.ContextTooLong)
        False -> classified
      }
    other -> other
  }
}

/// Anthropic returns 400 `invalid_request_error` for prompts past the model's
/// context window (`prompt is too long: N tokens > M maximum`).
fn too_long(message: Option(String)) -> Bool {
  let message = string.lowercase(option.unwrap(message, ""))
  string.contains(message, "prompt is too long")
  || string.contains(message, "exceed context limit")
}

fn reason(names: List(String)) -> Option(Refusal) {
  list.find_map(names, fn(name) {
    case name {
      "authentication_error" -> Ok(types.CredentialRejected)
      "permission_error" -> Ok(types.AccountBlocked(types.NotEntitled))
      "billing_error" -> Ok(types.AccountBlocked(types.OutOfCredit))
      "rate_limit_error" ->
        Ok(types.RateLimited(types.RateLimit(None, None, None)))
      "overloaded_error" -> Ok(types.Unavailable)
      "api_error" -> Ok(types.Failed)
      "request_too_large" -> Ok(types.ContextTooLong)
      "invalid_request_error" | "not_found_error" -> Ok(types.Rejected)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

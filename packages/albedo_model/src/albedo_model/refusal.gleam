//// Provider failure responses read once into `types.Refused`. A wire decodes
//// its own error body here, or in its format's module on top of `by_status`;
//// generic code then matches only `types.Refusal`.

import albedo_model.{type Error, type Refusal} as types
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// How a failure reads when the provider that met it did not explain it.
pub fn describe(error: Error) -> String {
  case error {
    types.Refused(_, Some(status), detail) ->
      "provider error (" <> int.to_string(status) <> "): " <> detail
    types.Refused(_, None, detail) -> "provider error: " <> detail
    types.InvalidRequest(message) -> "invalid request: " <> message
    types.ConnectionError(message) -> "connection error: " <> message
    types.Timeout(phase, waited_ms) ->
      "timed out during "
      <> types.phase_name(phase)
      <> " after "
      <> int.to_string(waited_ms)
      <> " ms"
    types.Cancelled -> "cancelled"
    types.InvalidEvent(message) -> "invalid event: " <> message
    types.EventTooLarge -> "event too large"
    types.UnexpectedEnd -> "unexpected end of stream"
    types.Looped -> "the model kept writing the same text"
    types.Unsupported(message) -> "unsupported: " <> message
  }
}

/// How a reply that ended in `types.ContentFiltered` reads to a person.
pub fn filtered(
  category: Option(String),
  explanation: Option(String),
) -> String {
  let category = case category {
    Some(category) -> " (" <> category <> ")"
    None -> ""
  }
  let explanation = case explanation {
    Some(explanation) -> ": " <> explanation
    None -> ""
  }
  "the provider's filter blocked this reply" <> category <> explanation
}

/// What a status alone says, for a body that names nothing more.
pub fn by_status(status: Int) -> Refusal {
  case status {
    401 -> types.CredentialRejected
    402 -> types.AccountBlocked(types.OutOfCredit)
    413 -> types.ContextTooLong
    429 -> types.RateLimited(types.RateLimit(None, None, None))
    502 | 503 | 504 | 520 | 521 | 522 | 523 | 524 | 529 -> types.Unavailable
    status if status >= 500 -> types.Failed
    _ -> types.Rejected
  }
}

/// A limit the provider attributed to the account, lifting at no stated time.
pub fn limited(limit: types.Limit) -> Refusal {
  types.RateLimited(types.RateLimit(Some(limit), None, None))
}

/// An HTTP failure from an OpenAI-compatible API:
/// `{"error": {"message", "type", "code"}}`.
pub fn openai(status: Int, body: String) -> Error {
  openai_failure(parse_said(body), Some(status), body)
}

/// The refusal a body names, else its status says. A 401 is the credential
/// whatever the body calls it.
pub fn named(status: Int, reason: Option(Refusal)) -> Refusal {
  case status, reason {
    401, _ | _, None -> by_status(status)
    _, Some(reason) -> reason
  }
}

/// Whether an OpenAI-compatible 429 names a spent quota or balance.
pub fn spent_quota(body: String) -> Bool {
  case openai(429, body) {
    types.Refused(
      types.RateLimited(types.RateLimit(Some(types.Lasting), ..)),
      ..,
    ) -> True
    _ -> False
  }
}

/// An `error` event inside an OpenAI-compatible stream, carrying its fields
/// at the top or nested under `error`.
pub fn openai_event(value: Dynamic, fallback: String) -> Error {
  openai_failure(event_said(value), None, fallback)
}

fn openai_failure(said: Said, status: Option(Int), fallback: String) -> Error {
  let classified = openai_classify(said)
  let reason = case status {
    Some(status) -> named(status, classified)
    None -> option.unwrap(classified, types.Failed)
  }
  let names = list.filter(said.names, diagnostic_name) |> list.unique
  let detail = case said.message, names, reason {
    None, _, _ -> fallback
    Some(text), [], _ -> text
    Some(text), ["invalid_request_error"], _ | Some(text), ["not_found"], _ ->
      text
    Some(text), _, types.Failed
    | Some(text), _, types.Rejected
    | Some(text), _, types.Unavailable
    -> "[" <> string.join(names, ", ") <> "] " <> text
    Some(text), _, _ -> text
  }
  types.Refused(reason, status, detail)
}

/// Keep short identifiers, never a free-form field or the event tag `error`.
fn diagnostic_name(name: String) -> Bool {
  use <- bool.guard(name == "error" || string.code_unit_size(name) > 64, False)
  let letter = fn(code) {
    code >= 65 && code <= 90 || code >= 97 && code <= 122
  }
  let codes =
    string.to_utf_codepoints(name) |> list.map(string.utf_codepoint_to_int)
  case codes {
    [] -> False
    [first, ..rest] ->
      letter(first)
      && list.all(rest, fn(code) {
        letter(code) || code >= 48 && code <= 57 || code == 95
      })
  }
}

/// The `type` and `code` names and the message of an error body.
pub type Said {
  Said(names: List(String), message: Option(String))
}

/// The error object of `body`, nested under `error` or at the top.
pub fn parse_said(body: String) -> Said {
  json.parse(body, decode.dynamic)
  |> result.map(event_said)
  |> result.unwrap(Said([], None))
}

/// The error object of a decoded event or body.
pub fn event_said(value: Dynamic) -> Said {
  case decode.run(value, decode.at(["error"], said_decoder())) {
    Ok(said) -> said
    Error(_) ->
      decode.run(value, said_decoder()) |> result.unwrap(Said([], None))
  }
}

fn said_decoder() -> decode.Decoder(Said) {
  let name =
    decode.one_of(decode.map(decode.string, Some), [
      decode.map(decode.int, fn(code) { Some(int.to_string(code)) }),
      decode.success(None),
    ])
  use kind <- decode.optional_field("type", None, name)
  use code <- decode.optional_field("code", None, name)
  use status <- decode.optional_field("status", None, name)
  use message <- decode.optional_field(
    "message",
    None,
    decode.optional(decode.string),
  )
  let names =
    [kind, code, status]
    |> option.values
    |> list.filter(fn(name) { name != "" })
  decode.success(Said(names, option.then(message, non_empty)))
}

fn non_empty(text: String) -> Option(String) {
  case string.trim(text) {
    "" -> None
    _ -> Some(text)
  }
}

fn openai_classify(said: Said) -> Option(Refusal) {
  case openai_reason(said.names) {
    Some(reason) -> Some(reason)
    None -> {
      // A broad server type must not hide a specific code such as a spent quota.
      use <- bool.guard(too_long(said.message), Some(types.ContextTooLong))
      use <- bool.guard(
        list.any(said.names, server_failure),
        Some(types.Unavailable),
      )
      None
    }
  }
}

fn server_failure(name: String) -> Bool {
  case string.lowercase(name) {
    "server_error" | "service_unavailable_error" | "vector_store_timeout" ->
      True
    _ -> False
  }
}

/// OpenAI-compatible providers such as DeepSeek and llama.cpp often return
/// HTTP 400 `invalid_request_error` without a `context_length_exceeded` code
/// when prompt plus completion limit exceeds the context window.
fn too_long(message: Option(String)) -> Bool {
  let message = string.lowercase(option.unwrap(message, ""))
  string.contains(message, "maximum context length")
  || string.contains(message, "context length exceeded")
  || string.contains(message, "context_length_exceeded")
  || string.contains(message, "exceeds the context")
  || string.contains(message, "exceeds the available context")
  || string.contains(message, "prompt is too long")
  || {
    string.contains(message, "prompt does not fit")
    && string.contains(message, "tokens and the context is")
  }
}

/// The error names OpenAI-compatible APIs use, including the compatible
/// gateways whose spent balance reads as a quota.
fn openai_reason(names: List(String)) -> Option(Refusal) {
  list.find_map(names, fn(name) {
    case string.lowercase(name) {
      "insufficient_quota"
      | "billing_hard_limit_reached"
      | "exceeded_current_quota_error"
      | "arrearage"
      | "throttling.allocationquota" -> Ok(limited(types.Lasting))
      "rate_limit_exceeded" | "rate_limit_error" | "requests" | "tokens" ->
        Ok(limited(types.Brief))
      "context_length_exceeded" -> Ok(types.ContextTooLong)
      "invalid_api_key" | "authentication_error" -> Ok(types.CredentialRejected)
      "model_not_found" -> Ok(types.ModelUnavailable)
      "server_is_overloaded" | "overloaded_error" | "slow_down" ->
        Ok(types.Unavailable)
      "content_filter" | "content_policy_violation" ->
        Ok(types.ContentRefused(Some(name)))
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

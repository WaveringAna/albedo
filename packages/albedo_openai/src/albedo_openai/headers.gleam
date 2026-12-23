//// Per-profile custom HTTP headers with `{session_id}` and `{session_name}`
//// substitution, shared by the OpenAI-compatible and Anthropic API
//// extensions.

import albedo_http
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/set
import gleam/string

/// A validated header template ready for per-request substitution.
pub type Header {
  Header(name: String, parts: List(Part))
}

/// One piece of a header value template.
pub type Part {
  Literal(String)
  SessionId
  SessionName
}

/// Header names albedo itself sets on every provider request: authentication
/// and HTTP framing. Allowing a profile to set them would duplicate or override
/// them and break every request.
const base_reserved = ["authorization", "content-type", "accept"]

/// Validate and parse configured profile headers. `reserved` names the
/// provider's own headers in addition to `base_reserved`. Rejects invalid HTTP
/// header names, reserved names, duplicate names differing only by case,
/// literal CR/LF characters, and unknown or unclosed `{placeholder}`
/// references.
pub fn validate(
  raw: Dict(String, String),
  reserved: List(String),
) -> Result(List(Header), String) {
  let reserved = list.map(reserved, string.lowercase)
  let entries =
    raw
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  use #(_, headers) <- result.map(
    list.try_fold(entries, #(set.new(), []), fn(acc, entry) {
      let #(seen, headers) = acc
      let #(name, value) = entry
      let lower = string.lowercase(name)
      use <- bool.guard(
        !albedo_http.is_field_name(name),
        Error("invalid header name in config.json: " <> name),
      )
      use <- bool.guard(
        list.contains(base_reserved, lower) || list.contains(reserved, lower),
        Error("reserved header name in config.json: " <> name),
      )
      use <- bool.guard(
        set.contains(seen, lower),
        Error("duplicate header name in config.json: " <> name),
      )
      use <- bool.guard(
        string.contains(value, "\r") || string.contains(value, "\n"),
        Error("header value for " <> name <> " must not contain CR or LF"),
      )
      use parts <- result.map(parse_template(value, []))
      #(set.insert(seen, lower), [Header(name:, parts:), ..headers])
    }),
  )
  list.reverse(headers)
}

fn parse_template(
  remaining: String,
  acc: List(Part),
) -> Result(List(Part), String) {
  case string.split_once(remaining, "{") {
    Error(Nil) ->
      case remaining {
        "" -> Ok(list.reverse(acc))
        literal -> Ok(list.reverse([Literal(literal), ..acc]))
      }
    Ok(#(before, after)) -> {
      let acc = case before {
        "" -> acc
        literal -> [Literal(literal), ..acc]
      }
      case string.split_once(after, "}") {
        Error(Nil) ->
          Error("unclosed header placeholder in config.json: {" <> after)
        Ok(#(placeholder, rest)) ->
          case placeholder {
            "session_id" -> parse_template(rest, [SessionId, ..acc])
            "session_name" -> parse_template(rest, [SessionName, ..acc])
            other ->
              Error(
                "unknown header placeholder in config.json: {" <> other <> "}",
              )
          }
      }
    }
  }
}

/// Expand validated header templates for one request. Control characters
/// (including CR and LF) are dropped from the substituted value; a header whose
/// substituted value is empty after sanitising is omitted.
pub fn expand(
  headers: List(Header),
  session_id: String,
  session_name: String,
) -> List(#(String, String)) {
  list.filter_map(headers, fn(header) {
    let rendered =
      header.parts
      |> list.map(fn(part) {
        case part {
          Literal(text) -> text
          SessionId -> session_id
          SessionName -> session_name
        }
      })
      |> string.concat
      |> sanitise_value
    case rendered {
      "" -> Error(Nil)
      value -> Ok(#(header.name, value))
    }
  })
}

/// Keep only plain printable ASCII header text (0x20..0x7E), dropping CR, LF,
/// control characters, and non-ASCII characters so session names cannot inject
/// or break HTTP headers.
fn sanitise_value(value: String) -> String {
  value
  |> string.to_utf_codepoints
  |> list.filter(fn(codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)
    code >= 0x20 && code <= 0x7E
  })
  |> string.from_utf_codepoints
}

/// Choose the session's current name from stored `sessions.Names`, or `""` when
/// the session has no row or only the unnamed default title.
pub fn session_name(
  given: String,
  family: Option(String),
  title: String,
) -> String {
  case given, family, title {
    "", Some(member), _ if member != "" -> member
    "", _, "new session" -> ""
    "", _, current -> current
    name, _, _ -> name
  }
}

/// What a model request says about its sender: `agent`, as the endpoint's
/// `/models` request names it, and the session in `session-id`, by which a
/// gateway keeps a conversation on one upstream account and prompt cache. An
/// empty id, or one that is not plain header text, sends no session.
pub fn identity(agent: String, session: String) -> List(#(String, String)) {
  let plain =
    session != ""
    && string.to_utf_codepoints(session)
    |> list.all(is_plain_session_codepoint)
  case plain {
    True -> [#("user-agent", agent), #("session-id", session)]
    False -> [#("user-agent", agent)]
  }
}

fn is_plain_session_codepoint(codepoint: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(codepoint)
  is_ascii_alnum_code(value) || value == 45 || value == 46 || value == 95
}

fn is_ascii_alnum_code(value: Int) -> Bool {
  { value >= 48 && value <= 57 }
  || { value >= 65 && value <= 90 }
  || { value >= 97 && value <= 122 }
}

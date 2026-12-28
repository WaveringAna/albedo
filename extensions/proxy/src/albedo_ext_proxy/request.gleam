//// Admission rules shared by the proxy's three request adapters.

import albedo_env/log
import albedo_model as types
import albedo_wire.{type Extras}
import albedo_wire/proxy as wire
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type DecodeError}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn route(requested: String) -> #(String, String) {
  string.split_once(requested, "/") |> result.unwrap(#(requested, ""))
}

pub fn log_unknown(route: String, extras: Extras) -> Nil {
  case dict.keys(extras) {
    [] -> Nil
    fields ->
      log.debug(
        "proxy ignored " <> route <> " fields: " <> string.join(fields, ", "),
      )
  }
}

// A rejected union can report a fallback variant's required fields after
// the discriminator failed. Preserve each route's original field diagnostic
// and read the offending tag only on this failure path.
pub fn messages(raw: Dynamic) -> Result(wire.ProxyMessagesRequest, String) {
  decode.run(raw, wire.proxy_messages_request_decoder())
  |> result.map_error(fn(errors) {
    case errors {
      [error, ..] -> message_error(raw, error, errors)
      [] -> fields(errors)
    }
  })
}

fn message_error(
  raw: Dynamic,
  error: DecodeError,
  errors: List(DecodeError),
) -> String {
  case error.path, error.expected {
    ["messages", m, "content", b, "type"], _ -> {
      let tag = rejected_tag(raw, error.path)
      let reason = case rejected_tag(raw, ["messages", m, "role"]), tag {
        "assistant", _ -> "text, thinking or tool_use block, got " <> tag
        _, "document" ->
          "text, image or tool_result block: the proxy carries no documents"
        _, _ -> "text, image or tool_result block, got " <> tag
      }
      rejected(error, "messages." <> m <> ".content." <> b, reason)
    }
    ["messages", m, "content", b, "source", "type"], _
    | ["messages", m, "content", b, "source"], "Dict"
    ->
      rejected(
        error,
        "messages." <> m <> ".content." <> b <> ".source",
        "base64 or file image source",
      )
    ["messages", m, "content", _], "Dict"
    | ["messages", m, "content"], "List"
    -> invalid("messages." <> m <> ".content", "String")
    ["messages", m], "no property named " <> _ ->
      invalid("messages." <> m, "object without unknown fields")
    ["messages", m, "role"], "one of user, assistant" ->
      invalid(
        "messages." <> m <> ".role",
        "ProxyMessagesRequestMessagesItemRole",
      )
    ["tool_choice", "type"], _ | ["tool_choice", "name"], "String" ->
      choice_error(raw, errors)
    _, _ -> fields(errors)
  }
}

fn choice_error(raw: Dynamic, errors: List(DecodeError)) -> String {
  case
    rejected_tag(raw, ["tool_choice", "type"]),
    rejected_tag(raw, ["tool_choice", "name"])
  {
    "auto", _ | "none", _ | "any", _ -> fields(errors)
    _, "" -> fields(errors) <> ", tool_choice (tool choice with a name)"
    _, _ -> fields(errors)
  }
}

pub fn responses(raw: Dynamic) -> Result(wire.ProxyResponsesRequest, String) {
  decode.run(raw, wire.proxy_responses_request_decoder())
  |> result.map_error(fn(errors) {
    case errors {
      [error, ..] -> response_error(raw, error, errors)
      [] -> fields(errors)
    }
  })
}

fn response_error(
  raw: Dynamic,
  error: DecodeError,
  errors: List(DecodeError),
) -> String {
  case error.path, error.expected {
    ["input", i, "type"], _ ->
      rejected(
        error,
        "input." <> i,
        "message, function_call, function_call_output or reasoning item, got "
          <> rejected_tag(raw, error.path),
      )
    ["input", _], "Dict" | ["input"], "List" -> invalid("input", "String")
    ["tools", i, "type"], _ | ["tools", i], "Dict" ->
      rejected(
        error,
        "tools." <> i,
        "function tool: the proxy runs no hosted tools, got "
          <> rejected_tag(raw, error.path),
      )
    ["text", "format", "type"], _ | ["text", "format"], "Dict" ->
      rejected(error, "text.format", "text, json_object or json_schema format")
    _, _ -> fields(errors)
  }
}

fn rejected(error: DecodeError, path: String, reason: String) -> String {
  case error.expected {
    "Dict" | "Field" | "String" ->
      fields([error]) <> ", " <> path <> " (" <> reason <> ")"
    _ -> invalid(path, reason)
  }
}

fn fields(errors: List(DecodeError)) -> String {
  case errors {
    [decode.DecodeError(path: ["tools"], found: "List", ..), ..]
    | [decode.DecodeError(path: ["stop_sequences"], found: "List", ..), ..] ->
      "invalid tool count or sampling options"
    [decode.DecodeError(path: ["temperature"], found: found, ..), ..]
      | [decode.DecodeError(path: ["top_p"], found: found, ..), ..]
      if found == "Int" || found == "Float"
    -> "invalid tool count or sampling options"
    // The previous message record reported the object, role and content
    // checks separately when an item was not an object.
    [
      decode.DecodeError(path: ["messages", _], expected: "Dict", ..) as item,
      ..
    ] -> describe([item, item, item])
    _ -> describe(list.unique(errors))
  }
}

fn describe(errors: List(DecodeError)) -> String {
  let fields =
    list.map(errors, fn(error) {
      let expected = case error.expected {
        "ProxyMessagesRequestToolChoiceType" -> "one of auto, any, tool, none"
        "ProxyMessagesToolType" -> "\"custom\""
        "ProxyInputMessageRole" -> "one of user, assistant, system, developer"
        "ProxyInputToolChoiceStringValue" ->
          "ProxyResponseToolChoiceStringValue"
        "String of 1 to 256 characters" | "String of 1 to 270000 characters" ->
          case error.path {
            ["previous_response_id"] -> error.expected
            _ -> "bounded string"
          }
        other -> other
      }
      string.join(error.path, ".") <> " (" <> expected <> ")"
    })
  "invalid request fields: " <> string.join(fields, ", ")
}

fn rejected_tag(raw: Dynamic, path: List(String)) -> String {
  let value =
    list.try_fold(path, raw, fn(value, key) {
      case int.parse(key) {
        Ok(index) -> {
          use rows <- result.try(
            decode.run(value, decode.list(decode.dynamic))
            |> result.replace_error(Nil),
          )
          list.first(list.drop(rows, index))
        }
        Error(_) ->
          decode.run(value, decode.at([key], decode.dynamic))
          |> result.replace_error(Nil)
      }
    })
  case value {
    Ok(tag) -> decode.run(tag, decode.string) |> result.unwrap("")
    Error(_) -> ""
  }
}

pub fn invalid(field: String, expected: String) -> String {
  "invalid request fields: " <> field <> " (" <> expected <> ")"
}

/// JSON Schema accepts 1.0 as an integer. The proxy requires a JSON integer
/// token and caps it at the largest exact client integer on every route.
pub fn token_limit(
  raw: Dynamic,
  field: String,
  limit: Option(Int),
) -> Result(Nil, String) {
  case limit {
    None -> Ok(Nil)
    Some(n) if n > 9_007_199_254_740_991 ->
      Error(invalid(field, "positive token limit"))
    Some(_) ->
      decode.run(raw, decode.at([field], decode.int))
      |> result.replace(Nil)
      |> result.replace_error(invalid(field, "Int"))
  }
}

/// minLength alone accepts whitespace.
pub fn nonblank(name: String, value: String) -> Result(Nil, String) {
  case string.trim(value) {
    "" -> Error(invalid(name, "bounded string"))
    _ -> Ok(Nil)
  }
}

/// Preserve the wire path for checks that need the translated value.
pub fn indexed(
  rows: List(a),
  path: String,
  read: fn(a, String) -> Result(b, String),
) -> Result(List(b), String) {
  rows
  |> list.index_map(fn(row, index) { #(row, index) })
  |> list.try_map(fn(pair) {
    read(pair.0, path <> "." <> int.to_string(pair.1))
  })
}

pub fn tool(
  name: String,
  description: Option(String),
  parameters: Option(Dynamic),
  strict: Option(Bool),
) -> types.Tool {
  let schema = case parameters {
    Some(value) -> types.encode_value(value)
    None ->
      json.object([
        #("type", json.string("object")),
        #("properties", json.object([])),
      ])
  }
  types.Tool(
    name,
    option.unwrap(description, ""),
    schema,
    option.unwrap(strict, False),
  )
}

pub fn effort(
  value: Option(String),
  field: String,
) -> Result(Option(types.Effort), String) {
  case value {
    None -> Ok(None)
    Some(name) ->
      types.parse_effort(name)
      |> result.map(Some)
      |> result.replace_error("invalid request fields: " <> field)
  }
}

//// Snapcompact's archive keeps the text it rendered for every row, so the
//// shared archive format must write a provider item byte for byte as
//// snapcompact's own serializer did before the formats were shared. The
//// oracle below is that serializer, kept verbatim. Generated Chat
//// Completions and Responses rows cover the shapes it decoded and the ones
//// it kept as raw JSON: null and missing fields, refusals, a
//// `reasoning_details` object, and calls with fields missing.
////
//// Defect: an archive line read through a decoder more or less lenient than
//// the old one, such as `"tool_calls": null` written as `¶ai:` instead of
//// the raw `¶turn:` line.

import albedo_bytes/scalars
import albedo_model as types
import albedo_model/replay
import albedo_property
import albedo_sdk/transcript
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import qcheck.{type Generator}

const message_chars = 8000

const result_chars = 1600

const call_args_chars = 1500

const args_bytes = 8192

pub fn archive_lines_keep_the_old_snapcompact_bytes_property_test() -> Nil {
  use body <- albedo_property.run(400, item_gen())
  // A shape the replay decoder refuses is never stored, so never archived.
  case json.parse(body.1, types.replay_decoder(body.0)) {
    Ok(item) -> {
      assert transcript.format_input(
          types.Replay(item),
          transcript.archive_format(
            message_chars,
            result_chars,
            call_args_chars,
          ),
        )
        == old_serialize_replay(item)
    }
    Error(_) -> Nil
  }
}

/// Regression: a Chat Completions answer whose `tool_calls` is null was
/// archived as raw JSON, and must stay so.
pub fn a_null_tool_calls_answer_stays_a_raw_line_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":\"hello\",\"tool_calls\":null}",
      types.replay_decoder(types.ChatCompletions),
    )
  let line =
    transcript.format_input(
      types.Replay(item),
      transcript.archive_format(message_chars, result_chars, call_args_chars),
    )
  assert line == old_serialize_replay(item)
  assert string.starts_with(line, "¶turn: ")
}

// Generated rows.

fn field_gen(
  name: String,
  values: List(json.Json),
) -> Generator(List(#(String, json.Json))) {
  qcheck.from_generators(
    qcheck.return([]),
    list.map(values, fn(value) { qcheck.return([#(name, value)]) }),
  )
}

fn call_json(id: String, name: String, arguments: String) -> json.Json {
  json.object([
    #("id", json.string(id)),
    #("type", json.string("function")),
    #(
      "function",
      json.object([
        #("name", json.string(name)),
        #("arguments", json.string(arguments)),
      ]),
    ),
  ])
}

const arguments = "{\"cmd\":\"ls -la\",\"limit\":3,\"deep\":{\"a\":[1,2]}}"

fn chat_gen() -> Generator(String) {
  use content <- qcheck.bind(
    field_gen("content", [
      json.null(),
      json.string(""),
      json.string("hello"),
      json.string("line\nbreak é"),
      json.int(5),
    ]),
  )
  use calls <- qcheck.bind(
    field_gen("tool_calls", [
      json.null(),
      json.preprocessed_array([]),
      json.preprocessed_array([call_json("call_1", "shell", arguments)]),
      json.preprocessed_array([
        call_json("call_1", "shell", "not json"),
        call_json("call_2", "python", "{}"),
      ]),
      json.preprocessed_array([json.object([#("id", json.int(1))])]),
      json.object([]),
    ]),
  )
  use refusal <- qcheck.bind(
    field_gen("refusal", [json.null(), json.string("no"), json.int(1)]),
  )
  use details <- qcheck.map(
    field_gen("reasoning_details", [
      json.object([]),
      json.preprocessed_array([]),
      json.null(),
    ]),
  )
  json.object(
    list.flatten([
      [#("role", json.string("assistant"))],
      content,
      calls,
      refusal,
      details,
    ]),
  )
  |> json.to_string
}

fn part_gen() -> Generator(json.Json) {
  qcheck.from_generators(
    qcheck.return(
      json.object([
        #("type", json.string("output_text")),
        #("text", json.string("said")),
      ]),
    ),
    [
      qcheck.return(
        json.object([
          #("type", json.string("refusal")),
          #("refusal", json.string("no")),
        ]),
      ),
      qcheck.return(json.object([#("text", json.null())])),
      qcheck.return(json.object([])),
      qcheck.return(json.object([#("text", json.string(" more"))])),
    ],
  )
}

fn responses_gen() -> Generator(String) {
  use kind <- qcheck.bind(
    qcheck.from_generators(qcheck.return("message"), [
      qcheck.return("function_call"),
      qcheck.return("reasoning"),
      qcheck.return(""),
    ]),
  )
  use parts <- qcheck.bind(qcheck.generic_list(
    part_gen(),
    qcheck.bounded_int(0, 3),
  ))
  use content <- qcheck.bind(
    field_gen("content", [json.null(), json.preprocessed_array(parts)]),
  )
  use call <- qcheck.map(
    field_gen("call_id", [json.string("call_9")])
    |> qcheck.map(
      list.append(_, [
        #("name", json.string("shell")),
        #("arguments", json.string(arguments)),
      ]),
    ),
  )
  let kind = case kind {
    "" -> []
    kind -> [#("type", json.string(kind))]
  }
  json.object(list.flatten([kind, content, call])) |> json.to_string
}

fn item_gen() -> Generator(#(types.Protocol, String)) {
  qcheck.from_generators(
    qcheck.map(chat_gen(), fn(body) { #(types.ChatCompletions, body) }),
    [qcheck.map(responses_gen(), fn(body) { #(types.Responses, body) })],
  )
}

// The oracle: snapcompact's serializer for a provider item, as it was.

fn old_serialize_replay(item: types.ReplayItem) -> String {
  let protocol = types.replay_protocol(item)
  case old_assistant_parts(item) {
    Ok(#("", [])) if protocol == types.Responses -> ""
    Ok(#(text, calls)) -> {
      let head = case text {
        "" -> "¶ai:"
        _ -> "¶ai: " <> cap(text, message_chars)
      }
      let calls =
        list.map(calls, fn(call) {
          "  → "
          <> call.name
          <> "("
          <> cap(format_args(cap(call.arguments, args_bytes)), call_args_chars)
          <> ")"
        })
      string.join([head, ..calls], "\n")
    }
    Error(_) ->
      "¶turn: " <> cap(json.to_string(types.replay_json(item)), message_chars)
  }
}

fn old_assistant_parts(
  item: types.ReplayItem,
) -> Result(#(String, List(types.ToolCall)), Nil) {
  let decoder = case types.replay_protocol(item) {
    types.ChatCompletions -> {
      use text <- decode.optional_field(
        "content",
        "",
        decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
      )
      use calls <- decode.optional_field(
        "tool_calls",
        [],
        decode.list(replay.tool_call_decoder()),
      )
      decode.success(#(text, calls))
    }
    types.Responses -> {
      use kind <- decode.field("type", decode.string)
      case kind {
        "message" -> {
          use parts <- decode.optional_field(
            "content",
            [],
            decode.list(decode.optional_field(
              "text",
              "",
              decode.string,
              decode.success,
            )),
          )
          decode.success(#(string.concat(parts), []))
        }
        "function_call" -> {
          use id <- decode.field("call_id", decode.string)
          use name <- decode.field("name", decode.string)
          use args <- decode.field("arguments", decode.string)
          decode.success(#("", [types.ToolCall(id, name, args)]))
        }
        _ -> decode.success(#("", []))
      }
    }
  }
  types.inspect_item(item, decoder) |> result.replace_error(Nil)
}

fn cap(text: String, limit: Int) -> String {
  case scalars.length(text) > limit {
    True -> scalars.take(text, limit) <> " [+truncated]"
    False -> text
  }
}

fn format_args(arguments: String) -> String {
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      case dict.is_empty(fields) {
        True -> arguments
        False -> format_fields(fields)
      }
    Error(_) -> arguments
  }
}

fn format_fields(fields: Dict(String, decode.Dynamic)) -> String {
  fields
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.map(fn(pair) {
    let value = case decode.run(pair.1, decode.string) {
      Ok(text) -> text
      Error(_) -> pair.1 |> types.encode_value |> json.to_string
    }
    pair.0 <> " = " <> value
  })
  |> string.join(", ")
}

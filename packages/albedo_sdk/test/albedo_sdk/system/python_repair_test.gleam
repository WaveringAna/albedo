//// The python repair rewrites only the degenerate python calls of a replay
//// item, across the three shapes a call takes: a Responses function call,
//// Chat Completions tool calls, and the Bedrock Converse blocks that mirror
//// them. Everything else must stay the same term, so its stored and sent
//// bytes do not change and a provider's prompt cache still matches. A daemon
//// scenario sees one shape per provider; this walks them all.

import albedo_json
import albedo_json/fields
import albedo_model as types
import albedo_property
import albedo_sdk/python_repair
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/string
import gleeunit/should
import qcheck

/// Cell source with two newline-escape lines, which the repair elides.
const degenerate = "# fix the tests\nnn  x = 1\nnn  y = 2\n"

const clean = "# fix the tests\nx = 1\ny = 2\n"

fn value(text: String) -> Dynamic {
  let assert Ok(parsed) = json.parse(text, decode.dynamic)
  parsed
}

fn arguments(code: String) -> String {
  json.object([#("code", json.string(code))]) |> json.to_string
}

fn responses_call(name: String, code: String) -> types.ReplayItem {
  types.replay_item(
    types.Responses,
    value(
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string("c1")),
        #("name", json.string(name)),
        #("arguments", json.string(arguments(code))),
      ])
      |> json.to_string,
    ),
  )
}

fn chat_call(id: String, name: String, code: String) -> json.Json {
  json.object([
    #("id", json.string(id)),
    #("type", json.string("function")),
    #(
      "function",
      json.object([
        #("name", json.string(name)),
        #("arguments", json.string(arguments(code))),
      ]),
    ),
  ])
}

fn tool_use(id: String, name: String, code: String) -> json.Json {
  json.object([
    #(
      "toolUse",
      json.object([
        #("toolUseId", json.string(id)),
        #("name", json.string(name)),
        #("input", json.object([#("code", json.string(code))])),
      ]),
    ),
  ])
}

/// A Bedrock Converse assistant message: its calls, and the blocks that
/// mirror them beside a text block.
fn converse_message(python_code: String) -> types.ReplayItem {
  types.replay_item(
    types.ChatCompletions,
    value(
      json.object([
        #("role", json.string("assistant")),
        #("content", json.string("running it")),
        #(
          "tool_calls",
          json.preprocessed_array([
            chat_call("p", "python", python_code),
            chat_call("o", "other", degenerate),
          ]),
        ),
        #(
          "reasoning_details",
          json.preprocessed_array([
            json.object([
              #("type", json.string("bedrock_converse")),
              #(
                "blocks",
                json.preprocessed_array([
                  json.object([#("text", json.string("running it"))]),
                  tool_use("p", "python", python_code),
                  tool_use("o", "other", degenerate),
                ]),
              ),
            ]),
          ]),
        ),
      ])
      |> json.to_string,
    ),
  )
}

fn bytes(item: types.ReplayItem) -> String {
  albedo_json.encode(types.replay_value(item))
}

fn unchanged(item: types.ReplayItem) -> Nil {
  let repaired = python_repair.replay_item(item)
  { repaired == item } |> should.be_true
  bytes(repaired) |> should.equal(bytes(item))
}

fn elided(code: String) -> Bool {
  string.starts_with(code, "# fix the tests\n# [cell source elided")
}

fn code_of(arguments: String) -> String {
  let assert Ok(code) =
    json.parse(arguments, decode.at(["code"], decode.string))
  code
}

pub fn calls_the_repair_does_not_touch_stay_the_same_term_test() -> Nil {
  unchanged(responses_call("python", clean))
  unchanged(responses_call("other", degenerate))
  unchanged(converse_message(clean))
  // A message that is not a call, and arguments that are not an object.
  unchanged(types.replay_item(
    types.Responses,
    value("{\"type\":\"message\",\"role\":\"assistant\",\"content\":[]}"),
  ))
  unchanged(types.replay_item(
    types.Responses,
    value(
      "{\"type\":\"function_call\",\"name\":\"python\",\"arguments\":\"not json\"}",
    ),
  ))
}

pub fn a_degenerate_responses_call_keeps_its_comment_test() -> Nil {
  let repaired = python_repair.replay_item(responses_call("python", degenerate))
  let assert Ok(arguments) =
    fields.string(types.replay_value(repaired), "arguments")
  code_of(arguments) |> elided |> should.be_true
}

pub fn a_converse_message_rewrites_only_its_python_call_and_block_test() -> Nil {
  let item = converse_message(degenerate)
  let repaired = types.replay_value(python_repair.replay_item(item))
  let original = types.replay_value(item)
  let assert Ok([python, other]) = fields.list(repaired, "tool_calls")
  let assert Ok([_, original_other]) = fields.list(original, "tool_calls")
  let assert Ok(function) = fields.object(python, "function")
  let assert Ok(arguments) = fields.string(function, "arguments")
  code_of(arguments) |> elided |> should.be_true
  other |> should.equal(original_other)

  let assert Ok([detail]) = fields.list(repaired, "reasoning_details")
  let assert Ok([text, python_block, other_block]) =
    fields.list(detail, "blocks")
  let assert Ok([detail_before]) = fields.list(original, "reasoning_details")
  let assert Ok([text_before, _, other_before]) =
    fields.list(detail_before, "blocks")
  albedo_json.encode(text) |> should.equal(albedo_json.encode(text_before))
  albedo_json.encode(other_block)
  |> should.equal(albedo_json.encode(other_before))
  let assert Ok(code) =
    decode.run(
      python_block,
      decode.at(["toolUse", "input", "code"], decode.string),
    )
  elided(code) |> should.be_true
  // Every other field of the message is kept as it was.
  list.each(["role", "content"], fn(field) {
    fields.string(repaired, field)
    |> should.equal(fields.string(original, field))
  })
}

/// Lines drawn from a small pool repeat often, with and without counters,
/// across ASCII and non-ASCII edges the trim treats as grapheme clusters.
fn source() -> qcheck.Generator(String) {
  let pick = fn(first: String, rest: List(String)) {
    qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
  }
  let indent = pick("", ["    ", "\t", " \u{0301}", "\r", " \r\n "])
  let body =
    pick("value1 = compute(alpha, beta)", [
      "value2 = compute(alpha, beta)",
      "valueA = compute(alpha, beta)",
      "value1 = compute(alpha, gamma)",
      "result = values[0] + offset_count",
      "# a comment long enough to be kept",
      "résumé = résumé_count + 1",
      "nn  x = 1",
      "u32 }",
      "short = 1",
      "counter_value = 42",
    ])
  let trailing = pick("", [" ", "\r", "\t ", "\u{0301}", " \u{0301}"])
  let line = qcheck.map3(indent, body, trailing, fn(a, b, c) { a <> b <> c })
  let block =
    qcheck.map3(
      qcheck.list_from(line) |> qcheck.map(list.take(_, 2)),
      qcheck.bounded_int(1, 4),
      line,
      fn(lines, times, single) {
        list.repeat([single, ..lines], times) |> list.flatten
      },
    )
  qcheck.list_from(block)
  |> qcheck.map(fn(blocks) { list.flatten(blocks) |> string.join("\n") })
}

pub fn python_source_matches_the_reference_property_test() -> Nil {
  albedo_property.run(400, source(), fn(code: String) -> Nil {
    assert python_repair.python_source(code) == reference_source(code)
  })
}

// The verdict as first written, for sources without NUL: OTP's grapheme trim
// and the counter regex on every line.
fn reference_source(code: String) -> Bool {
  let lines = string.split(code, "\n")
  reference_prefixes(lines, 0) >= 2 || reference_repeated(lines)
}

fn reference_prefixes(lines: List(String), count: Int) -> Int {
  case lines {
    _ if count >= 2 -> count
    [line, ..rest] -> {
      let line = otp_trim(line, Trailing, codepoints("\r"))
      let corrupted = case line {
        "n" <> rest -> corrupted_rest(otp_trim(rest, Leading, codepoints("n")))
        "u00004e" <> rest | "u32" <> rest | "u33" <> rest | "u4e" <> rest ->
          corrupted_rest(rest)
        "gpui" <> rest -> corrupted_rest(strip_gpui(rest))
        _ -> False
      }
      case corrupted {
        True -> reference_prefixes(rest, count + 1)
        False -> reference_prefixes(rest, count)
      }
    }
    [] -> count
  }
}

fn corrupted_rest(rest: String) -> Bool {
  case rest {
    "  " <> rest -> otp_trim(rest, Leading, codepoints(" ")) != ""
    _ -> otp_trim(rest, Trailing, codepoints(" \t")) == "}"
  }
}

fn strip_gpui(rest: String) -> String {
  case rest {
    "gpui" <> rest -> strip_gpui(rest)
    "gpu" <> rest -> rest
    _ -> rest
  }
}

fn reference_repeated(lines: List(String)) -> Bool {
  let kept =
    list.filter_map(lines, fn(line) {
      let trimmed = otp_trim(line, Both, codepoints(" \t\r"))
      case
        string.code_unit_size(trimmed) > 20 && !string.starts_with(trimmed, "#")
      {
        True ->
          Ok(
            re_replace(trimmed, "\\b([A-Za-z_]+)[0-9A-F]\\b", "\\1", [Global])
            |> iolist_to_string,
          )
        False -> Error(Nil)
      }
    })
  run_of_four(kept) || run_of_pairs(kept)
}

fn run_of_four(lines: List(String)) -> Bool {
  case lines {
    [a, b, c, d, ..] if a == b && b == c && c == d -> True
    [_, ..rest] -> run_of_four(rest)
    [] -> False
  }
}

fn run_of_pairs(lines: List(String)) -> Bool {
  case lines {
    [a, b, c, d, e, f, ..] if a == c && c == e && b == d && d == f -> True
    [_, ..rest] -> run_of_pairs(rest)
    [] -> False
  }
}

fn codepoints(text: String) -> List(UtfCodepoint) {
  string.to_utf_codepoints(text)
}

type Direction {
  Leading
  Trailing
  Both
}

type ReOption {
  Global
}

@external(erlang, "string", "trim")
fn otp_trim(
  text: String,
  direction: Direction,
  characters: List(UtfCodepoint),
) -> String

@external(erlang, "re", "replace")
fn re_replace(
  text: String,
  pattern: String,
  replacement: String,
  options: List(ReOption),
) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_string(data: Dynamic) -> String

//// The spotlight protocol: lines and a question in, one relevance per line out.

import albedo_bytes/scalars
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub fn request(
  model: String,
  thinking: String,
  question: String,
  source: String,
  lines: List(String),
) -> json.Json {
  json.object([
    #("model", json.string(model)),
    #("thinking", json.string(thinking)),
    #("state", json.object([#("intent", json.string(question))])),
    #("source", json.string(source)),
    #("items", json.array(lines, json.string)),
    #(
      "questions",
      json.object([
        #(
          "line",
          json.object([
            #(
              "probe",
              json.string(
                "To answer \"" <> question <> "\", the key line is: `",
              ),
            ),
          ]),
        ),
      ]),
    ),
  ])
}

/// The scores of an answer to `count` lines.
pub fn scores(
  status: Int,
  body: BitArray,
  count: Int,
) -> Result(List(Float), String) {
  let body = bit_array.to_string(body) |> result.unwrap("")
  case status {
    200 -> {
      let number =
        decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
      use scores <- result.try(
        json.parse(
          body,
          decode.at(["answers", "line", "scores"], decode.list(number)),
        )
        |> result.replace_error("the ask endpoint sent no scores"),
      )
      case list.length(scores) == count {
        True -> Ok(scores)
        False -> Error("the ask endpoint scored another number of lines")
      }
    }
    _ ->
      Error(
        "the ask endpoint answered HTTP "
        <> int.to_string(status)
        <> ": "
        <> scalars.take(string.trim(body), 300),
      )
  }
}

//// The `/embeddings` request an OpenAI-compatible endpoint takes, and its
//// answer.

import albedo_bytes/scalars
import albedo_sdk/retrieval
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// `role` goes out as `input_type`, for a server whose model embeds a query
/// and a document differently. OpenAI's own API has no such field.
fn request(
  model: String,
  role: Option(retrieval.Role),
  texts: List(String),
) -> json.Json {
  json.object([
    #("model", json.string(model)),
    #("input", json.array(texts, json.string)),
    ..case role {
      None -> []
      Some(retrieval.Query) -> [#("input_type", json.string("query"))]
      Some(retrieval.Document) -> [#("input_type", json.string("document"))]
    }
  ])
}

/// Embed with `post`, which sends one body. A strict server refuses a field it
/// does not know, so a refused body is sent again without the role.
pub fn embed(
  post: fn(json.Json) -> Result(#(Int, BitArray), String),
  model: String,
  role: Option(retrieval.Role),
  texts: List(String),
) -> Result(List(retrieval.Vector), String) {
  use answer <- result.try(post(request(model, role, texts)))
  use #(status, body) <- result.try(case answer.0, role {
    400, Some(_) | 422, Some(_) -> post(request(model, None, texts))
    _, _ -> Ok(answer)
  })
  vectors(status, body, list.length(texts))
}

/// The vectors of an answer to `count` texts, in the order they were sent.
fn vectors(
  status: Int,
  body: BitArray,
  count: Int,
) -> Result(List(retrieval.Vector), String) {
  let body = bit_array.to_string(body) |> result.unwrap("")
  case status {
    200 -> {
      use rows <- result.try(
        json.parse(body, decode.at(["data"], decode.list(row())))
        |> result.replace_error("the endpoint sent no embeddings"),
      )
      let rows = list.sort(rows, fn(a, b) { int.compare(a.0, b.0) })
      let sizes = list.map(rows, fn(row) { list.length(row.1) }) |> list.unique
      let ordered =
        list.index_map(rows, fn(row, index) { row.0 == index })
        |> list.all(fn(same) { same })
      case ordered && list.length(rows) == count, sizes {
        True, [] -> Ok([])
        True, [size] if size > 0 -> Ok(list.map(rows, fn(row) { row.1 }))
        _, _ -> Error("the endpoint did not send one embedding per text")
      }
    }
    _ ->
      Error(
        "the endpoint answered HTTP "
        <> int.to_string(status)
        <> ": "
        <> scalars.take(string.trim(body), 300),
      )
  }
}

fn row() -> decode.Decoder(#(Int, retrieval.Vector)) {
  let number =
    decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
  use index <- decode.field("index", decode.int)
  use vector <- decode.field("embedding", decode.list(number))
  decode.success(#(index, vector))
}

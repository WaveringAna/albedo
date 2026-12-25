//// The `/embeddings` request an OpenAI-compatible endpoint takes, and its
//// answer.

import albedo_bytes/scalars
import albedo_sdk/retrieval
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

fn request(
  model: String,
  texts: List(String),
  options: List(#(String, json.Json)),
) -> json.Json {
  json.object([
    #("model", json.string(model)),
    #("input", json.array(texts, json.string)),
    ..options
  ])
}

fn options(
  texts: retrieval.Texts,
  takes_role: Bool,
) -> List(#(String, json.Json)) {
  let options = [
    #("dimensions", json.int(texts.numbers)),
    #("encoding_format", json.string("base64")),
  ]
  case takes_role, texts.role {
    False, _ -> options
    True, retrieval.Query -> [#("input_type", json.string("query")), ..options]
    True, retrieval.Document -> [
      #("input_type", json.string("document")),
      ..options
    ]
  }
}

/// Embed with `post`, which sends one body. `takes_role` is for a server whose
/// model embeds a query and a document differently, sent as `input_type`;
/// OpenAI's own API has no such field. A strict server refuses a field it
/// does not know, so a refused body is sent again without the options.
pub fn embed(
  post: fn(json.Json) -> Result(#(Int, BitArray), String),
  model: String,
  takes_role: Bool,
  texts: retrieval.Texts,
) -> Result(List(retrieval.Vector), String) {
  use answer <- result.try(
    post(request(model, texts.texts, options(texts, takes_role))),
  )
  use #(status, body) <- result.try(case answer.0 {
    400 | 422 -> post(request(model, texts.texts, []))
    _ -> Ok(answer)
  })
  vectors(status, body, list.length(texts.texts))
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
  use vector <- decode.field(
    "embedding",
    decode.one_of(decode.then(decode.string, packed), [decode.list(number)]),
  )
  decode.success(#(index, vector))
}

/// Base64 of 32-bit floats, least significant byte first.
fn packed(text: String) -> decode.Decoder(retrieval.Vector) {
  case bit_array.base64_decode(text) |> result.try(floats(_, [])) {
    Ok(vector) -> decode.success(vector)
    Error(Nil) -> decode.failure([], "Base64Floats")
  }
}

fn floats(
  bytes: BitArray,
  read: retrieval.Vector,
) -> Result(retrieval.Vector, Nil) {
  case bytes {
    <<>> -> Ok(list.reverse(read))
    <<number:float-32-little, rest:bits>> -> floats(rest, [number, ..read])
    _ -> Error(Nil)
  }
}

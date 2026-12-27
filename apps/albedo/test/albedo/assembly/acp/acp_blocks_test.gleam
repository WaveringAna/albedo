//// The daemon checks an ACP prompt's blocks itself, before anything is
//// admitted: the adapter's own checks (cli/internal/acp) do not protect a
//// client that posts `acp_prompt` inputs directly.
////
//// Defects: a block with one broken constraint that the decoder accepts
//// (negative size, both or neither resource payload, a malformed blob, an
//// unknown type or field, a file URI that names no local path, an image
//// whose bytes do not match its type), or a valid block it refuses. The
//// generator builds valid prompts of every block kind and breaks at most
//// one field of one block; the request goes through `http_api.input` and
//// `acp.images` as `POST /sessions/{id}/inputs` reads it. This replaced
//// the invalid-block and invalid-URI cases of `e2e/scenarios/clients/acp_test.py`.

import albedo/assembly/acp/acp
import albedo/http/http_api
import albedo_property
import gleam/bit_array
import gleam/http/request
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import qcheck.{type Generator}

/// A 1x1 PNG.
const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

type Break {
  NegativeSize
  BothPayloads
  NoPayload
  MalformedBlob
  UnknownType
  UnknownField
  BadFileUri(String)
  MismatchedImage
  TruncatedImage
  MissingText
}

type Kind {
  Text
  Image
  ResourceText
  ResourceBlob
  Link
}

const valid_uris = [
  "file:///tmp/a", "file:///tmp/%C3%A9%20b", "file://localhost/tmp/a",
  "http://127.0.0.1/fetch-me", "https://example.com/a?b=1#c", "urn:isbn:1",
]

const bad_file_uris = [
  "file://remote/tmp/a", "file:///tmp/%zz", "file:relative",
  "file://user@localhost/tmp/a", "file://localhost:1/tmp/a", "file:///tmp/%00",
  "file:///tmp/a%+A", "file://localhost", "file:///tmp/a?", "file:///tmp/a#",
  "relative",
]

fn block(kind: Kind, break: option.Option(Break), seed: Int) -> Json {
  let texts = ["hi", "é漢🌙", "", "/compact"]
  let text = case list.drop(texts, seed % 4) {
    [t, ..] -> t
    [] -> "hi"
  }
  let extra = case break {
    Some(UnknownField) -> [#("extra", json.bool(True))]
    _ -> []
  }
  let kind_name = block_type(break, _)
  case kind {
    Text ->
      json.object([
        #("type", kind_name("text")),
        ..list.append(
          case break {
            Some(MissingText) -> []
            _ -> [#("text", json.string(text))]
          },
          extra,
        )
      ])
    Image ->
      json.object([
        #("type", kind_name("image")),
        #(
          "mime_type",
          json.string(case break {
            Some(MismatchedImage) -> "image/jpeg"
            _ -> "image/png"
          }),
        ),
        #(
          "data",
          json.string(case break {
            Some(TruncatedImage) -> "iVBORw0KGgo="
            _ -> png
          }),
        ),
        ..extra
      ])
    ResourceText | ResourceBlob -> {
      let payload = resource_payload(kind, break, text, seed)
      json.object([
        #("type", kind_name("resource")),
        #(
          "resource",
          json.object([#("uri", json.string("file:///tmp/x.txt")), ..payload]),
        ),
        ..extra
      ])
    }
    Link -> {
      let uri = link_uri(break, seed)
      json.object([
        #("type", kind_name("resource_link")),
        #("uri", json.string(uri)),
        #("name", json.string("x")),
        #(
          "size",
          json.int(case break {
            Some(NegativeSize) -> -1
            _ -> seed
          }),
        ),
        ..extra
      ])
    }
  }
}

fn resource_payload(
  kind: Kind,
  break: option.Option(Break),
  text: String,
  seed: Int,
) -> List(#(String, Json)) {
  let blob = bit_array.base64_encode(<<text:utf8, seed:size(16)>>, True)
  case kind, break {
    _, Some(BothPayloads) -> [
      #("text", json.string(text)),
      #("blob", json.string(blob)),
    ]
    _, Some(NoPayload) -> []
    _, Some(MalformedBlob) -> [#("blob", json.string("%%%"))]
    ResourceText, _ -> [#("text", json.string(text))]
    _, _ -> [#("blob", json.string(blob))]
  }
}

fn link_uri(break: option.Option(Break), seed: Int) -> String {
  case break {
    Some(BadFileUri(uri)) -> uri
    _ ->
      case list.drop(valid_uris, seed % list.length(valid_uris)) {
        [uri, ..] -> uri
        [] -> "file:///tmp/a"
      }
  }
}

fn block_type(break: option.Option(Break), name: String) -> Json {
  case break {
    Some(UnknownType) -> json.string("audio")
    _ -> json.string(name)
  }
}

/// The breaks that apply to a block of `kind`.
fn breaks(kind: Kind) -> List(Break) {
  let any = [UnknownType, UnknownField]
  case kind {
    Text -> [MissingText, ..any]
    Image -> [MismatchedImage, TruncatedImage, ..any]
    ResourceText | ResourceBlob -> [
      BothPayloads,
      NoPayload,
      MalformedBlob,
      ..any
    ]
    Link ->
      list.append([NegativeSize, ..list.map(bad_file_uris, BadFileUri)], any)
  }
}

type Case {
  Case(kinds: List(#(Kind, Int)), broken: option.Option(#(Int, Break)))
}

fn case_() -> Generator(Case) {
  let kind =
    qcheck.from_generators(qcheck.return(Text), [
      qcheck.return(Image),
      qcheck.return(ResourceText),
      qcheck.return(ResourceBlob),
      qcheck.return(Link),
    ])
  use kinds <- qcheck.bind(qcheck.generic_list(
    qcheck.tuple2(kind, qcheck.bounded_int(0, 40)),
    qcheck.bounded_int(1, 4),
  ))
  use at <- qcheck.bind(qcheck.bounded_int(0, list.length(kinds) - 1))
  use which <- qcheck.bind(qcheck.bounded_int(0, 20))
  use broken <- qcheck.map(qcheck.bool())
  let assert [#(target, _), ..] = list.drop(kinds, at)
  let options = breaks(target)
  let assert [chosen, ..] = list.drop(options, which % list.length(options))
  Case(kinds, case broken {
    True -> Some(#(at, chosen))
    False -> None
  })
}

fn accepted(blocks: List(Json)) -> Bool {
  let body =
    json.object([
      #("kind", json.string("acp_prompt")),
      #("blocks", json.preprocessed_array(blocks)),
    ])
  let req =
    request.new()
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(json.to_string(body)))
  case http_api.input(req) {
    Ok(http_api.AcpPromptInput(decoded)) ->
      list.length(decoded) == list.length(blocks)
      && acp.images(decoded) != Error(Nil)
    _ -> False
  }
}

pub fn a_prompt_is_accepted_only_when_every_block_is_valid_test() -> Nil {
  use case_ <- albedo_property.run(400, case_())
  let blocks =
    list.index_map(case_.kinds, fn(entry, i) {
      let break = case case_.broken {
        Some(#(at, break)) if at == i -> Some(break)
        _ -> None
      }
      block(entry.0, break, entry.1)
    })
  assert accepted(blocks) == { case_.broken == None }
}

/// The prompt as a whole: one to 256 blocks, at most 10 of them images.
pub fn a_prompt_has_one_to_256_blocks_and_at_most_ten_images_test() -> Nil {
  let text = block(Text, None, 0)
  let image = block(Image, None, 0)
  assert !accepted([])
  assert accepted(list.repeat(text, 256))
  assert !accepted(list.repeat(text, 257))
  assert accepted(list.repeat(image, 10))
  assert !accepted(list.repeat(image, 11))
}

pub fn embedded_contents_are_only_in_the_model_prompt_test() -> Nil {
  use sample <- albedo_property.run(
    100,
    qcheck.tuple2(qcheck.bool(), qcheck.string()),
  )
  let #(blob, text) = sample
  let encoded = bit_array.base64_encode(bit_array.from_string(text), True)
  let #(payload, kind, contents) = case blob {
    True -> #(acp.ResourceBlob(encoded), "base64", encoded)
    False -> #(acp.ResourceText(text), "text", text)
  }
  let resource = acp.Resource("urn:example", None, payload, None)
  let blocks = [acp.EmbeddedResource(resource, None, None)]
  let label = "[Embedded resource urn:example, " <> kind <> "]"
  assert acp.render_display(blocks) == label
  assert acp.render_model(blocks)
    == label <> "\n" <> contents <> "\n[End embedded resource]"
}

//// A message can have a valid transport shape but fail admission. Its
//// original text and media must reach the receipt lookup even then. A
//// schema check here used to discard those decisions before replay.

import albedo/http/http_api
import albedo_property
import gleam/http
import gleam/http/request
import gleam/json
import gleam/option.{None}
import qcheck

pub fn rejected_messages_keep_their_submission_identity_test() -> Nil {
  use blank <- albedo_property.run(
    32,
    qcheck.generic_string(
      qcheck.codepoint_from_strings(" ", ["\n", "\t"]),
      qcheck.bounded_int(0, 32),
    ),
  )
  let submit = fn(images) {
    let message =
      json.object([
        #("kind", json.string("message")),
        #("text", json.string(blank)),
        #("images", json.preprocessed_array(images)),
      ])
    request.new()
    |> request.set_method(http.Put)
    |> request.set_header("content-type", "application/json")
    |> request.set_body(<<json.to_string(message):utf8>>)
    |> http_api.input
  }
  let assert Ok(empty) = submit([])
  assert empty == http_api.MessageInput(blank, [], [], [], None, None)
  let image =
    json.object([
      #("mime_type", json.string("image/gif")),
      #("data", json.string("AAAA")),
    ])
  let assert Ok(unsupported) = submit([image])
  assert unsupported
    == http_api.MessageInput(
      blank,
      [http_api.ImageUpload("image/gif", "AAAA")],
      [],
      [],
      None,
      None,
    )
}

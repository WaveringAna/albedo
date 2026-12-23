//// A turn holds the pictures its tools made inline, while a strategy that reads
//// the transcript answers with the stored ones. A result sent without its time
//// during the turn and with it after breaks the provider's cached prefix.

import albedo/context/provider_request
import albedo/kernel/result_view
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/transcript
import gleam/list
import gleam/option.{None, Some}

const payload = "iVBORw0KGgo="

fn result(images: List(types.Image)) -> types.Input {
  types.ToolOutput("call", "drawn", images)
}

fn inline() -> types.Image {
  let assert Ok(image) = types.image("image/png", payload, 2, 2, 8)
  image
}

fn stored() -> types.Image {
  let hash = types.image_identity(inline())
  let assert Ok(image) =
    types.stored_image("image/png", hash, 12, fn() { Ok(payload) }, 2, 2, 8)
  image
}

fn entries(images: List(types.Image)) -> List(transcript.Entry) {
  [types.User("draw"), result(images), types.Assistant("done")]
  |> list.index_map(fn(input, index) {
    transcript.Entry(input, Some(index * 1000), None, None, None, None, True)
  })
}

pub fn a_live_picture_reads_as_its_stored_one_test() -> Nil {
  let live = entries([inline()])
  let shown = [
    types.User("memory"),
    result([stored()]),
    types.Assistant("done"),
  ]
  let matched = provider_request.match_entries(live, shown)
  assert list.map(matched, fn(entry) { entry.timestamp })
    == [None, Some(1000), Some(2000)]
  let inputs = list.map(live, fn(entry) { entry.input })
  assert compaction.common_suffix(inputs, shown) == 2
  let texts = fn(entries) {
    result_view.request_entries(entries, result_view.fresh()).0
    |> list.filter_map(fn(input) {
      case input {
        types.ToolOutput(_, text, _) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  }
  assert texts(matched) == texts(entries([stored()]))
}

pub fn another_picture_is_not_the_same_result_test() -> Nil {
  let assert Ok(other) = types.image("image/png", "iVBORw0KGgs=", 2, 2, 8)
  assert compaction.common_suffix([result([inline()])], [result([other])]) == 0
  assert compaction.common_suffix([result([inline()])], [result([])]) == 0
}

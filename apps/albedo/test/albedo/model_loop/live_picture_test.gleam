//// A row keeps the whole transcript entry, so a picture a strategy rewrites
//// stays on the same row with the same time and source.

import albedo_model as types
import albedo_sdk/compaction/row
import albedo_sdk/transcript
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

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
    transcript.Entry(
      input,
      Some(index * 1000),
      None,
      None,
      Some(transcript.SourceRef("s", index + 1)),
      None,
      True,
    )
  })
}

pub fn a_row_keeps_its_entry_when_its_picture_is_rewritten_test() -> Nil {
  let assert Ok(rows) = row.history(entries([inline()]))
  let assert [_, result_row, _] = rows
  let rewritten = row.rewrite(result_row, result([stored()]))
  row.same(result_row, rewritten) |> should.be_true
  row.time(rewritten) |> should.equal(Some(1000))
  row.entry(rewritten).source
  |> should.equal(Some(transcript.SourceRef("s", 2)))
  row.entry(rewritten).input |> should.equal(result([stored()]))
}

pub fn wrote_rows_have_no_identity_or_time_test() -> Nil {
  let wrote = row.wrote(result([stored()]))
  row.time(wrote) |> should.equal(None)
  row.entry(wrote).source |> should.equal(None)
  row.same(wrote, wrote) |> should.be_false
}

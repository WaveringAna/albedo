//// A cell's journaled images must stay readable through the handle that may
//// read the cell. Python recovery reads its own call's cell through a handle
//// bound to the session, without `History`; a reader built from that handle
//// before the journal authorized the session fails every read, so the
//// recovered result loses its pictures. Only the journal and a real store see
//// the stored bytes, so this runs in process against both.

import albedo/kernel as python
import albedo/kernel/journal
import albedo/kernel/protocol/cell_status
import albedo/records/history/conversation
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/images
import albedo_sdk/storage
import gleam/bit_array
import gleam/option.{None, Some}

pub fn a_recovered_cell_reads_its_stored_image_through_a_bound_handle_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let host = storage.host(ledger)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) = journal.initialise(host)
  let picture = <<"a picture the cell showed":utf8>>
  let assert Ok(image) =
    types.image(
      "image/png",
      bit_array.base64_encode(picture, True),
      1,
      1,
      bit_array.byte_size(picture),
    )
  let outcome =
    python.Outcome(
      id: "owner/call",
      status: cell_status.Succeeded,
      output: "",
      value: "",
      truncated: False,
      images: [image],
      image_errors: [],
      duration: None,
    )
  let assert Ok(Nil) =
    journal.settle(
      host,
      "owner/call",
      Ok(python.Report(outcome, None)),
      [],
      Some(#("owner", "show()")),
    )
  // The handle a tool call's context carries: the session's own, declaring
  // nothing.
  let bound =
    storage.new(ledger, "fixture", [])
    |> storage.declare([])
    |> storage.bind("owner")

  let assert Ok(journal.Cell(outcome: Some(Ok(recovered)), ..)) =
    journal.find_call(bound, "owner/call")
  let assert [stored] = recovered.images
  assert images.bytes(bound, stored) == Ok(picture)
}

//// Kernel image wire decoding and old journal records must survive format
//// changes; synthetic corrupted and legacy records cannot arise in E2E.

import albedo/generated/sql/records/storage/images_sql
import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/kernel/cell_storage
import albedo/kernel/commands/python_tool
import albedo/kernel/journal as cells
import albedo/kernel/migrations/cell_images
import albedo/kernel/protocol/cell_status
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import sqlight

/// A PNG signature and IHDR header for a 2x3 image: enough for the header
/// check a stored record gets on load.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAAD"

pub fn the_kernel_decoder_reads_images_at_the_boundary_test() -> Result(
  python.Outcome,
  json.DecodeError,
) {
  let frame = fn(images) {
    json.object([
      #("id", json.string("cell")),
      #("status", json.string("ok")),
      #("output", json.string("")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
      ..images
    ])
    |> json.to_string
  }
  // A kernel from before images sends no field at all.
  let assert Ok(plain) = json.parse(frame([]), python.outcome_decoder())
  #(plain.images, plain.image_errors) |> should.equal(#([], []))
  // Whole PNGs, IEND included: the daemon refuses an image cut short.
  let small = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"
  let wide = "iVBORw0KGgoAAAANSUhEUgAAAAUAAAADCAIAAADUVFKvAAAAAElFTkSuQmCC"
  let images =
    json.array([small, "bm90IGFuIGltYWdl", wide, "not base64!"], json.string)
  let assert Ok(mixed) =
    json.parse(frame([#("images", images)]), python.outcome_decoder())
  // Both lists keep the order the cell showed its images in.
  mixed.images
  |> list.map(fn(image) {
    let #(_, width, height, _) = types.image_meta(image)
    #(width, height)
  })
  |> should.equal([#(2, 3), #(5, 3)])
  mixed.image_errors
  |> should.equal([
    "image 2: not a PNG, JPEG or WebP image, or a whole WAV, MP3, AAC, FLAC, Ogg, MP4 or WebM clip albedo can read",
    "image 4: not a PNG, JPEG or WebP image, or a whole WAV, MP3, AAC, FLAC, Ogg, MP4 or WebM clip albedo can read",
  ])
  // A wrong shape is a broken kernel, not an unreadable image.
  let assert Error(_) =
    json.parse(
      frame([#("images", json.array([1], json.int))]),
      python.outcome_decoder(),
    )
}

/// The record shapes albedo stored before tool results carried images.
type LegacyInput {
  ToolOutput(String, String)
}

type LegacyOutcome {
  Outcome(String, cell_status.CellStatus, String, String, Bool)
}

pub fn records_saved_before_images_still_load_test() -> Nil {
  let assert Ok(input) =
    unpack_input(term_to_binary(#(1, ToolOutput("call", "text"))))
  input |> should.equal(types.ToolOutput("call", "text", []))
  let saved = Outcome("cell", cell_status.Succeeded, "out", "'v'", False)
  let assert Ok(Ok(outcome)) = unpack_cell(term_to_binary(#(1, Ok(saved))))
  outcome
  |> should.equal(python.Outcome(
    "cell",
    cell_status.Succeeded,
    "out",
    "'v'",
    False,
    [],
    [],
    None,
  ))
}

pub fn large_cell_results_round_trip_and_image_references_stay_visible_test() -> Nil {
  let output = string.repeat("a line of output\n", 1024)
  let outcome =
    python.Outcome(
      "cell",
      cell_status.Succeeded,
      output,
      "1",
      False,
      [],
      [],
      Some(1.5),
    )
  let bytes = cell_codec.pack(Ok(outcome))
  assert bit_array.byte_size(bytes) < string.code_unit_size(output)
  unpack_cell(bytes) |> should.equal(Ok(Ok(outcome)))

  let assert Ok(image) =
    types.stored_image("image/png", "p", 900, fn() { Error(Nil) }, 2, 3, 600)
  let with_image =
    cell_codec.pack(Ok(python.Outcome(..outcome, images: [image])))
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = cells.initialise(storage.host(ledger))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO cells(id,session,source,status,payload) VALUES('cell','s','show_image(...)','finished',?)",
      [sqlight.blob(with_image)],
    )
  assert store.query(ledger, cell_storage.session_hashes(_, "s")) == Ok(["p"])
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_journaled_image_is_checked_again_on_load_test() -> Nil {
  // Journaled before cells were timed, so its duration is unknown.
  let assert Ok(Ok(outcome)) = unpack_cell(journaled_png(2))
  outcome.duration |> should.equal(None)
  // The payload is 2 pixels wide; a record claiming 9 was altered.
  unpack_cell(journaled_png(9)) |> should.equal(Error(Nil))
}

/// A journaled cell outcome carrying one PNG, built term by term.
fn journaled_png(width: Int) -> BitArray {
  let atom = fn(name) { atom.to_dynamic(atom.create(name)) }
  let image =
    dynamic.array([
      atom("image"),
      dynamic.string("image/png"),
      dynamic.string(png),
      dynamic.int(width),
      dynamic.int(3),
      dynamic.int(24),
    ])
  let outcome =
    dynamic.array([
      atom("outcome"),
      dynamic.string("cell"),
      atom("succeeded"),
      dynamic.string(""),
      dynamic.string(""),
      dynamic.bool(False),
      dynamic.list([image]),
      dynamic.list([]),
    ])
  term_to_binary(#(1, Ok(outcome)))
}

/// Legacy cell records are not producible by the current daemon wire format.
pub fn old_cell_images_migrate_without_losing_their_readers_test() -> Nil {
  let path = scratch.database()
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = store.query(ledger, images_sql.create_schema)
  cell_images.run(ledger, path <> ".missing-backup") |> should.equal(Ok(0))
  let assert Ok(_) = cells.initialise(storage.host(ledger))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO cells(id,session,source,status,payload) VALUES('cell','s','show_image(...)','finished',?)",
      [sqlight.blob(journaled_png(2))],
    )
  let backup = path <> ".backup"
  cell_images.run(ledger, backup) |> should.equal(Ok(1))
  cell_images.run(ledger, backup) |> should.equal(Ok(0))
  let assert Ok(cell) = cells.get(storage.host(ledger), "cell")
  let assert Some(Ok(outcome)) = cell.outcome
  let assert [stored] = outcome.images
  let assert types.StoredData(read: read, ..) = types.image_data(stored)
  read() |> should.equal(Ok(png))
  let assert Ok([kind]) =
    store_fixture.read(
      ledger,
      "SELECT typeof(data) FROM images",
      [],
      decode.field(0, decode.string, decode.success),
    )
  kind |> should.equal("blob")
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
  scratch.remove_database(backup)
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a) -> BitArray

fn unpack_input(bytes: BitArray) -> Result(types.Input, Nil) {
  transcript_codec.unpack(bytes, fn(_) { Error(Nil) })
}

fn unpack_cell(
  bytes: BitArray,
) -> Result(Result(python.Outcome, python.Error), Nil) {
  cell_codec.unpack(bytes, fn(_) { Error(Nil) })
}

/// current kernels refuse at the call, and only an older kernel reaches this check.
pub fn clips_past_the_room_stay_back_test() -> Nil {
  let clip = fn(size) {
    let assert Ok(image) =
      types.stored_image("audio/wav", "h", size, fn() { Error(Nil) }, 0, 0, 1)
    image
  }
  let assert Ok(picture) =
    types.stored_image("image/png", "p", 900, fn() { Error(Nil) }, 2, 3, 600)
  let limits = types.ImageLimits(..types.any_images, clip_budget: 12_582_912)
  let #(kept, errors) =
    python_tool.within_room(
      [clip(60), picture, clip(50), clip(40)],
      100,
      limits,
    )
  kept |> should.equal([clip(60), picture, clip(40)])
  let assert [error] = errors
  let assert True =
    error
    == "audio/wav clip not attached: these clips take 0 MiB, and the session's clips already hold 12 MiB of the 12 MiB one request carries; await commands.shake() lists the session's media and drops what it no longer needs"
  let #(kept, _) = python_tool.within_room([clip(60)], 0, limits)
  kept |> should.equal([])
}

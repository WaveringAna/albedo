import albedo/kernel as python
import albedo/kernel/journal
import albedo/kernel/protocol/blobs
import albedo/kernel/protocol/cell_media
import albedo/kernel/protocol/frame
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_image
import albedo_model as types
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result

pub fn a_large_host_clip_resolves_only_for_its_own_unfinished_cell_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.host(db)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(cell) = journal.begin(scope, "owner", "pass")
  let size = 9 * 1024 * 1024
  let audio = <<
    "RIFF":utf8,
    { size + 36 }:little-size(32),
    "WAVEfmt ":utf8,
    16:little-size(32),
    1:little-size(16),
    1:little-size(16),
    8000:little-size(32),
    16_000:little-size(32),
    2:little-size(16),
    16:little-size(16),
    "data":utf8,
    size:little-size(32),
    0:size(
      size
      * 8
    ),
  >>
  assert result.is_error(cell_media.stage(db, "owner", cell, audio))
  let assert Ok(Nil) = journal.mark_started(scope, cell, None)
  assert result.is_error(cell_media.stage(db, "other", cell, audio))
  let assert Ok(media) = cell_media.stage(db, "owner", cell, audio)
  assert media.bytes == size + 44
  assert result.is_error(cell_media.read(db, "other", cell, media.id))
  assert result.is_error(cell_media.read(db, "owner", "wrong-cell", media.id))

  let marker = json.object([#("host_media", json.string(media.id))])
  let assert Ok(body) =
    json.object([
      #("type", json.string("done")),
      #("id", json.string(cell)),
      #("status", json.string("ok")),
      #("output", json.string("")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
      #("images", json.preprocessed_array([marker, marker])),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  let #(resolved, _) =
    blobs.resolve(blobs.new(), frame.read(body), fn(cell, receipt) {
      cell_media.read(db, "owner", cell, receipt)
    })
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [image] = outcome.images
  assert types.image_meta(image) == #("audio/wav", 0, 0, size + 44)
  let assert [_] = outcome.image_errors
  let assert Ok(Nil) = journal.finish(scope, cell, Error(python.Lost))
  assert result.is_error(cell_media.read(db, "owner", cell, media.id))
  assert store.close(db) == Ok(Nil)
}

@external(erlang, "crypto", "strong_rand_bytes")
fn random_bytes(count: Int) -> BitArray

@external(erlang, "zlib", "compress")
fn deflate(data: BitArray) -> BitArray

@external(erlang, "erlang", "crc32")
fn crc32(data: BitArray) -> Int

/// A whole RGB PNG of random pixels, which deflate cannot shrink.
fn noise_png(width: Int, height: Int) -> BitArray {
  let chunk = fn(kind: String, data: BitArray) {
    let body = <<kind:utf8, data:bits>>
    <<bit_array.byte_size(data):size(32), body:bits, crc32(body):size(32)>>
  }
  let rows =
    list.repeat(Nil, height)
    |> list.map(fn(_) { <<0, random_bytes(width * 3):bits>> })
    |> bit_array.concat
  <<
    137,
    80,
    78,
    71,
    13,
    10,
    26,
    10,
    chunk("IHDR", <<width:size(32), height:size(32), 8, 2, 0, 0, 0>>):bits,
    chunk("IDAT", deflate(rows)):bits,
    chunk("IEND", <<>>):bits,
  >>
}

fn staged(
  payload: BitArray,
) -> #(Result(#(BitArray, albedo_image.Image), String), store.Store) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.host(db)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(cell) = journal.begin(scope, "owner", "pass")
  let assert Ok(Nil) = journal.mark_started(scope, cell, None)
  let shown = {
    use receipt <- result.try(cell_media.stage(db, "owner", cell, payload))
    let assert Ok(bytes) = cell_media.read(db, "owner", cell, receipt.id)
    let image =
      albedo_image.Image(
        receipt.mime_type,
        receipt.width,
        receipt.height,
        receipt.bytes,
      )
    Ok(#(bytes, image))
  }
  #(shown, db)
}

pub fn an_oversized_image_is_scaled_down_to_fit_test() -> Nil {
  let width = 1800
  let height = 1200
  let original = noise_png(width, height)
  assert bit_array.byte_size(original) > types.max_image_bytes
  let #(shown, db) = staged(original)
  let assert Ok(#(bytes, image)) = shown
  assert image.mime_type == "image/png"
  assert image.bytes <= types.max_image_bytes
  assert image.bytes == bit_array.byte_size(bytes)
  assert image.width < width
  // The edges keep their 3:2 ratio to within a pixel's rounding.
  assert int.absolute_value(image.width * 2 - image.height * 3) <= 3
  let assert Ok(inspected) =
    albedo_image.inspect_media_bytes(bytes, types.max_image_bytes)
  assert inspected == image
  assert store.close(db) == Ok(Nil)
}

pub fn an_image_within_the_limit_is_staged_as_it_is_test() -> Nil {
  let original = noise_png(64, 48)
  let #(shown, db) = staged(original)
  let assert Ok(#(bytes, image)) = shown
  assert bytes == original
  assert #(image.mime_type, image.width, image.height) == #("image/png", 64, 48)
  assert store.close(db) == Ok(Nil)
}

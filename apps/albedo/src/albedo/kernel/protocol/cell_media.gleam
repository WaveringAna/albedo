//// receipts survive a daemon restart until the cell finishes or the hold expires.

import albedo/generated/sql/kernel/journal_sql
import albedo_bytes/ids
import albedo_clock
import albedo_image
import albedo_model as types
import albedo_sdk/host
import albedo_sdk/renderer
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/float
import gleam/int
import gleam/result

const session_limit = 67_108_864

const cell_limit = 4

const lifetime_ms = 7_200_000

/// How many times an oversized image is scaled down again, each time to 4/5
/// of the edge, before staging gives up.
const fit_attempts = 5

const too_big = "this file is too big for albedo to show"

pub fn stage(
  owner: store.Store,
  session: String,
  cell: String,
  payload: BitArray,
) -> Result(host.MediaReceipt, String) {
  use info <- result.try(
    albedo_image.inspect_media_bytes(payload, types.max_clip_bytes)
    |> result.replace_error(
      "albedo can't read this as a complete image or clip",
    ),
  )
  use #(payload, info) <- result.try(fitted(payload, info))
  let receipt = ids.random_hex(16)
  let now = albedo_clock.system_ms()
  use _ <- result.map(
    store.query(owner, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(journal_sql.expire_media(db:, now:))
        journal_sql.stage_media(
          db:,
          receipt:,
          session:,
          cell:,
          payload:,
          expires_at: now + lifetime_ms,
          cell_limit:,
          bytes_limit: session_limit,
        )
        |> albedo_sqlite.first(
          missing: "the cell isn't running or has no room for more media",
        )
      })
    }),
  )
  host.MediaReceipt(
    receipt,
    info.mime_type,
    info.width,
    info.height,
    info.bytes,
  )
}

/// An image over the image limit, scaled down to fit it; any other file as it
/// is. Only an image can pass the clip limit and still be over its own, so
/// an oversized clip never reaches the renderer.
fn fitted(
  payload: BitArray,
  info: albedo_image.Image,
) -> Result(#(BitArray, albedo_image.Image), String) {
  let limit = types.max_bytes(info.mime_type)
  use <- bool.guard(info.bytes <= limit, Ok(#(payload, info)))
  // Compressed size follows area, so aim the first try at the limit.
  let share =
    float.square_root(int.to_float(limit) /. int.to_float(info.bytes))
    |> result.unwrap(1.0)
  let edge = int.max(info.width, info.height)
  let aim = float.truncate(int.to_float(edge) *. share *. 0.9)
  scale_down(payload, int.max(aim, 1), limit, fit_attempts)
}

/// Scales the original to `edge`, again from the original at 4/5 of it while
/// the copy is still over `limit`.
fn scale_down(
  payload: BitArray,
  edge: Int,
  limit: Int,
  attempts: Int,
) -> Result(#(BitArray, albedo_image.Image), String) {
  use #(mime_type, bytes, width, height, size) <- result.try(
    renderer.fit_bytes(payload, edge) |> result.replace_error(too_big),
  )
  case size <= limit, attempts {
    True, _ -> Ok(#(bytes, albedo_image.Image(mime_type, width, height, size)))
    False, 0 -> Error(too_big)
    False, _ ->
      scale_down(payload, int.max(edge * 4 / 5, 1), limit, attempts - 1)
  }
}

pub fn read(
  owner: store.Store,
  session: String,
  cell: String,
  receipt: String,
) -> Result(BitArray, String) {
  let now = albedo_clock.system_ms()
  store.reading(owner, journal_sql.read_media(
    db: _,
    session:,
    cell:,
    receipt:,
    now:,
  ))
  |> albedo_sqlite.first(
    missing: "that media is no longer available to this cell. show it again",
  )
}

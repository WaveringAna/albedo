//// Image payloads stored once by content hash, out of transcript rows.
////
//// A transcript row keeps an image's hash and metadata; its decoded bytes live
//// in `images`. Loading a session therefore reads references, and a payload is
//// read only while a request body is written, as a deferred body part.
//// Rows are content-addressed, so forks and repeated screenshots share one copy.
//// Payload reads and inserts live in `albedo_sdk/images`; this module
//// keeps the schema, externalizing writes, release, and elision. Thumbnails
//// and the copies sent to models (`image_copies`) are derived from a
//// payload and released with it.

import albedo/generated/sql/records/storage/images_sql
import albedo/kernel/cell_codec
import albedo/kernel/cell_storage
import albedo/records/storage/operations
import albedo_bytes
import albedo_bytes/digest
import albedo_clock
import albedo_model as types
import albedo_sdk/core_tables
import albedo_sdk/image_codec
import albedo_sdk/image_fit
import albedo_sdk/note
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(images_sql.create_schema(db:))
  images_sql.add_copy_dimensions(db:) |> result.replace(Nil)
}

/// The partial index holds only legacy TEXT payloads, so the boot-time
/// conversion check reads an empty index instead of every image row.
/// The reads and writes `core_store.tables` gathers for `sdk/images`.
pub fn operations() -> core_tables.Images {
  core_tables.Images(payload:, insert:)
}

/// Older databases can hold TEXT rows until their startup migration
/// completes, so the text form is read first, then the bytes.
fn payload(
  db: sqlight.Connection,
  hash: String,
) -> Result(Option(core_tables.Payload), String) {
  use text <- result.try(images_sql.legacy_text_payload(db:, hash:))
  case text {
    [data, ..] -> Ok(Some(core_tables.Text(data)))
    [] ->
      images_sql.blob_payload(db:, hash:)
      |> result.map(fn(found) {
        list.first(found)
        |> option.from_result
        |> option.map(core_tables.Bytes)
      })
  }
}

/// A cached fitted thumbnail for `(hash, edge)`, when one has been stored.
pub fn thumbnail(
  ledger: store.Store,
  hash: String,
  edge: Int,
) -> Result(Option(#(String, BitArray)), String) {
  use rows <- result.map(
    store.snapshot(ledger, images_sql.thumbnail(db: _, hash:, edge:)),
  )
  list.first(rows)
  |> option.from_result
  |> option.map(fn(row) { #(row.mime_type, row.data) })
}

/// Stores a derived thumbnail for `(hash, edge)`, keeping any existing row.
pub fn save_thumbnail(
  ledger: store.Store,
  hash: String,
  edge: Int,
  mime_type: String,
  data: BitArray,
) -> Result(Nil, String) {
  store.writing(ledger, images_sql.save_thumbnail(
    db: _,
    hash:,
    edge:,
    mime_type:,
    data:,
  ))
}

pub type Copy {
  Copied(mime_type: String, hash: String, bytes: Int, width: Int, height: Int)
  Uncopied(reason: String)
}

pub fn copy(
  ledger: store.Store,
  source: String,
  profile: String,
) -> Result(Option(Copy), String) {
  let now = albedo_clock.system_ms()
  store.reading(ledger, images_sql.copy_metadata(db: _, source:, profile:, now:))
  |> result.map(fn(found) {
    list.first(found)
    |> option.from_result
    |> option.map(fn(row) {
      case row.mime_type, row.hash, row.bytes {
        Some(mime_type), Some(hash), Some(bytes) ->
          Copied(mime_type, hash, bytes, row.width, row.height)
        _, _, _ -> Uncopied(option.unwrap(row.failure, "no copy"))
      }
    })
  })
}

pub fn copy_payload(
  ledger: store.Store,
  source: String,
  profile: String,
) -> Result(String, Nil) {
  store.reading(ledger, images_sql.copy_payload(db: _, source:, profile:))
  |> result.replace_error(Nil)
  |> result.try(list.first)
  |> result.map(image_codec.encode_base64)
}

pub fn copy_source_exists(ledger: store.Store, source: String) -> Bool {
  store.reading(ledger, images_sql.copy_source_exists(db: _, source:))
  == Ok([1])
}

pub type Derived {
  Derived(mime_type: String, data: BitArray, width: Int, height: Int)
}

/// A failure without retry_at sticks, since only a due row gets replaced.
/// An encode that outlives its source is refused by the foreign key.
pub fn save_copy(
  ledger: store.Store,
  source: String,
  profile: String,
  made: Result(Derived, String),
  retry_at: Option(Int),
) -> Result(Nil, String) {
  let #(mime_type, hash, data, width, height, failure) = case made {
    Ok(Derived(mime_type, data, width, height)) -> #(
      Some(mime_type),
      Some(digest.hex(digest.sha256(<<image_codec.encode_base64(data):utf8>>))),
      Some(data),
      width,
      height,
      None,
    )
    Error(reason) -> #(None, None, None, 0, 0, Some(reason))
  }
  let due_before = albedo_clock.system_ms()
  store.writing(ledger, images_sql.save_copy(
    db: _,
    source:,
    profile:,
    mime_type:,
    hash:,
    data:,
    width:,
    height:,
    failure:,
    retry_at:,
    due_before:,
  ))
}

/// Live writes and the legacy transcript migration share this insertion.
fn insert(
  db: sqlight.Connection,
  blobs: List(#(String, String)),
) -> Result(Nil, String) {
  list.try_each(blobs, fn(blob) {
    use data <- result.try(
      albedo_bytes.base64_decode(blob.1)
      |> result.replace_error("invalid base64 image payload"),
    )
    images_sql.insert_image(db:, hash: Some(blob.0), data:)
  })
}

/// The input with its inline images replaced by stored references, after
/// writing their payloads. Runs inside the caller's transaction.
pub fn externalize(
  db: sqlight.Connection,
  input: types.Input,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Input, String) {
  let #(stored, blobs) = image_codec.externalize(input, read)
  use _ <- result.try(insert(db, blobs))
  Ok(stored)
}

/// Hashes the given session's rows reference, read before those rows are
/// deleted so `release` can drop payloads nothing else needs.
pub fn session_hashes(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  images_sql.image_payloads(db:, session:)
  |> result.map(fn(rows) {
    list.flat_map(rows, image_codec.hashes) |> list.unique
  })
}

/// Deletes payloads no transcript row, pinned prompt, or cell still names.
/// The rows naming images are read through the partial indexes
/// `transcript_images` and `cells_images`, so every query here repeats their
/// `instr` condition; without it SQLite reads every payload in the database.
/// A packed reference holds the hash text verbatim beside its `stored_data`
/// tag, so one read of the tagged rows answers for every candidate.
pub fn release(
  db: sqlight.Connection,
  candidates: List(String),
) -> Result(Nil, String) {
  use <- bool.guard(candidates == [], Ok(Nil))
  use rows <- result.try(images_sql.all_image_payloads(db:))
  use cells <- result.try(cell_storage.image_payloads(db))
  let named = image_codec.referenced(list.append(rows, cells), candidates)
  candidates
  |> list.filter(fn(hash) { !list.contains(named, hash) })
  |> list.try_each(fn(hash) {
    use _ <- result.try(images_sql.delete_thumbnail(db:, hash:))
    use _ <- result.try(images_sql.delete_copies(db:, source: hash))
    images_sql.delete_image(db:, hash:)
  })
}

/// Drops the images of tool outputs a committed compaction left out of the
/// prepared request: the row and its Python cell keep their text plus a
/// marker, and payloads nothing else names are released. User uploads stay;
/// their hashes are part of the saved compaction cut.
pub fn elide_evicted(
  ledger: store.Store,
  session: String,
  retained_calls: List(String),
) -> Result(Int, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      elide_rows(db, session, None, fn(call) {
        !list.contains(retained_calls, call)
      })
    })
  })
}

/// Drops the images of tool outputs written before `cutoff_ms` the way
/// compaction drops evicted ones, and answers how many rows changed. A session
/// `loaded` holds its history in memory, so it waits for a later sweep; the
/// check runs on the writer, where a starting session registers itself, so
/// none can load between the check and the commit. User uploads stay.
pub fn elide_older_than(
  ledger: store.Store,
  cutoff_ms: Int,
  loaded: fn(String) -> Bool,
) -> Result(Int, String) {
  use sessions <- result.try(
    store.reading(ledger, images_sql.old_image_sessions(
      db: _,
      cutoff: cutoff_ms,
    )),
  )
  list.try_fold(sessions, 0, fn(total, session) {
    store.query(ledger, fn(db) {
      use <- bool.guard(loaded(session), Ok(0))
      store.transaction(db, fn() {
        elide_rows(db, session, Some(cutoff_ms), fn(_) { True })
      })
    })
    |> result.map(fn(count) { total + count })
  })
}

/// Elides the session's tool outputs that still hold a stored image, match
/// the optional cutoff and whose call `drop` accepts.
fn elide_rows(
  db: sqlight.Connection,
  session: String,
  cutoff: Option(Int),
  drop: fn(String) -> Bool,
) -> Result(Int, String) {
  use rows <- result.try(case cutoff {
    Some(cutoff) -> images_sql.old_tool_images(db:, session:, cutoff:)
    None -> images_sql.tool_images(db:, session:)
  })
  let evicted =
    list.filter_map(rows, fn(row) {
      case transcript_codec.elide_tool_images(row.payload) {
        Ok(#(call, payload, hashes)) ->
          case drop(call) {
            True -> Ok(#(row.seq, session <> "/" <> call, payload, hashes))
            False -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  use _ <- result.try(
    list.try_each(evicted, fn(row) {
      let saved = transcript_codec.store(row.2)
      use _ <- result.try(images_sql.write_transcript_payload(
        db:,
        seq: row.0,
        payload: saved.payload,
        raw_bytes: saved.raw_bytes,
      ))
      elide_cell(db, row.1)
    }),
  )
  let hashes = list.flat_map(evicted, fn(row) { row.3 }) |> list.unique
  use gone <- result.try(not_shown(db, session, hashes))
  use fitted <- result.try(unfit(db, session, gone))
  use _ <- result.try(release(db, list.append(hashes, fitted.1)))
  Ok(list.length(evicted))
}

fn not_shown(
  db: sqlight.Connection,
  session: String,
  hashes: List(String),
) -> Result(List(String), String) {
  use <- bool.guard(hashes == [], Ok([]))
  use rows <- result.map(images_sql.message_image_payloads(db:, session:))
  let shown = image_codec.referenced(rows, hashes)
  list.filter(hashes, fn(hash) { !list.contains(shown, hash) })
}

pub type Place {
  Place(seq: Int, call: Option(String))
}

pub type Media {
  Media(
    hash: String,
    mime_type: String,
    bytes: Int,
    size: Int,
    places: List(Place),
  )
}

pub fn media(
  ledger: store.Store,
  session: String,
) -> Result(List(Media), String) {
  use rows <- result.map(
    store.reading(ledger, images_sql.message_images(db: _, session:)),
  )
  rows
  |> list.flat_map(fn(row) {
    let #(call, images) = shown(row.payload)
    list.filter_map(images, fn(image) {
      case types.image_data(image) {
        types.StoredData(hash:, size:, ..) -> {
          let #(mime_type, _, _, bytes) = types.image_meta(image)
          Ok(Media(hash, mime_type, bytes, size, [Place(row.seq, call)]))
        }
        types.InlineData(_) | types.HeldData(_) -> Error(Nil)
      }
    })
  })
  |> list.fold([], fn(found: List(Media), seen) {
    case list.any(found, fn(media) { media.hash == seen.hash }) {
      False -> [seen, ..found]
      True ->
        list.map(found, fn(media) {
          case media.hash == seen.hash {
            True ->
              Media(..media, places: list.append(media.places, seen.places))
            False -> media
          }
        })
    }
  })
  |> list.reverse
}

fn shown(payload: BitArray) -> #(Option(String), List(types.Image)) {
  case transcript_codec.unpack(payload, no_read) {
    Ok(types.UserImage(_, images)) -> #(None, images)
    Ok(types.ToolOutput(id, _, images)) -> #(Some(id), images)
    _ -> #(None, [])
  }
}

/// with hold the payloads wait for release_unnamed,
/// since a running request may still read them
pub fn shake(
  ledger: store.Store,
  session: String,
  hashes: List(String),
  hold: Bool,
) -> Result(#(Int, List(String)), String) {
  let drop = fn(images) {
    shaken(images, fn(image) {
      list.contains(hashes, types.image_identity(image))
    })
  }
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use rows <- result.try(images_sql.message_images(db:, session:))
      let changed =
        list.filter_map(rows, fn(row) {
          shake_input(row.payload, drop)
          |> result.map(fn(shaken) { #(row.seq, shaken) })
        })
      use _ <- result.try(
        list.try_each(changed, fn(row) {
          let #(seq, #(input, dropped, markers)) = row
          let saved = transcript_codec.store(transcript_codec.pack(input))
          use _ <- result.try(images_sql.write_transcript_payload(
            db:,
            seq:,
            payload: saved.payload,
            raw_bytes: saved.raw_bytes,
          ))
          operations.shake_display(
            db,
            session,
            seq,
            list.map(dropped, fn(image) {
              let #(mime_type, width, height, bytes) = types.image_meta(image)
              operations.ImageMetadata(mime_type, width, height, bytes)
            }),
            markers,
          )
        }),
      )
      use fitted <- result.try(unfit(db, session, hashes))
      use cells <- result.try(cell_storage.image_payloads_of(db, session))
      use _ <- result.try(list.try_each(cells, shake_cell_in(db, drop, _)))
      let payloads = list.append(hashes, fitted.1)
      let rows = list.length(changed) + fitted.0
      case hold {
        True -> Ok(#(rows, payloads))
        False -> release(db, payloads) |> result.replace(#(rows, []))
      }
    })
  })
}

fn shake_cell_in(
  db: sqlight.Connection,
  drop: fn(List(types.Image)) -> Result(Shaken, Nil),
  cell: #(String, BitArray),
) -> Result(Nil, String) {
  let dropped =
    cell_codec.drop_images(cell.1, fn(images) {
      drop(images)
      |> result.map(fn(shaken) { #(shaken.kept, shaken.markers) })
    })
  case dropped {
    Ok(shaken) -> cell_storage.write_payload(db, cell.0, shaken)
    Error(Nil) -> Ok(Nil)
  }
}

pub fn release_unnamed(
  ledger: store.Store,
  candidates: List(String),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() { release(db, candidates) })
  })
}

fn shake_input(
  payload: BitArray,
  drop: fn(List(types.Image)) -> Result(Shaken, Nil),
) -> Result(#(types.Input, List(types.Image), String), Nil) {
  case transcript_codec.unpack(payload, no_read) {
    Ok(types.UserImage(text, images)) -> {
      use Shaken(kept, dropped, markers) <- result.map(drop(images))
      let input = case kept {
        [] -> types.User(text <> markers)
        _ -> types.UserImage(text <> markers, kept)
      }
      #(input, dropped, markers)
    }
    Ok(types.ToolOutput(id, output, images)) -> {
      use Shaken(kept, dropped, markers) <- result.map(drop(images))
      #(types.ToolOutput(id, output <> markers, kept), dropped, markers)
    }
    _ -> Error(Nil)
  }
}

type Shaken {
  Shaken(kept: List(types.Image), dropped: List(types.Image), markers: String)
}

fn shaken(
  images: List(types.Image),
  drop: fn(types.Image) -> Bool,
) -> Result(Shaken, Nil) {
  case list.partition(images, drop) {
    #([], _) -> Error(Nil)
    #(dropped, kept) ->
      Ok(Shaken(kept, dropped, string.concat(list.map(dropped, marker))))
  }
}

fn marker(image: types.Image) -> String {
  let #(mime_type, _, _, _) = types.image_meta(image)
  let what = case types.media_kind(image) {
    types.Picture -> " image"
    _ -> " clip"
  }
  "\n[" <> mime_type <> what <> " removed by shake]"
}

fn unfit(
  db: sqlight.Connection,
  session: String,
  hashes: List(String),
) -> Result(#(Int, List(String)), String) {
  use rows <- result.try(
    images_sql.fits(db:, session:)
    |> result.map(list.map(_, fn(row) { #(row.seq, row.payload) })),
  )
  let fits =
    list.filter_map(rows, fn(row) {
      transcript_codec.unpack_fit(row.1, no_read)
      |> result.map(fn(fit) { #(row.0, fit) })
    })
    |> scaled_from(hashes)
  use _ <- result.map(
    list.try_each(fits, fn(row) {
      let #(seq, fit) = row
      let kind =
        transcript.Note(
          image_fit.origin,
          note.body(image_fit.origin, fit.note) |> result.unwrap(fit.note),
        )
      let saved =
        transcript_codec.store(transcript_codec.pack(types.User(fit.note)))
      images_sql.restore_fit(
        db:,
        payload: saved.payload,
        raw_bytes: saved.raw_bytes,
        row_kind: Some(transcript.kind_json(kind)),
        seq:,
      )
    }),
  )
  #(
    list.length(fits),
    list.map(fits, fn(row) { types.image_identity({ row.1 }.image) }),
  )
}

fn scaled_from(
  fits: List(#(Int, transcript.ImageFit)),
  hashes: List(String),
) -> List(#(Int, transcript.ImageFit)) {
  case
    list.partition(fits, fn(row) { list.contains(hashes, { row.1 }.source) })
  {
    #([], _) -> []
    #(found, rest) ->
      list.append(
        found,
        scaled_from(
          rest,
          list.map(found, fn(row) { types.image_identity({ row.1 }.image) }),
        ),
      )
  }
}

fn no_read(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}

/// Remove image references from the cell when its tool output is evicted.
fn elide_cell(db: sqlight.Connection, id: String) -> Result(Nil, String) {
  case cell_storage.payloads_of_call(db, id) {
    Ok(rows) ->
      list.try_each(rows, fn(row) {
        case cell_codec.elide_images(row.1) {
          Ok(elided) -> cell_storage.write_payload(db, row.0, elided)
          Error(_) -> Ok(Nil)
        }
      })
    _ -> Ok(Nil)
  }
}

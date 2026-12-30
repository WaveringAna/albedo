//// Moves cached frames from base64 text to their PNG bytes, and long archive
//// text into compressed frames. A build without this reads the emptied text
//// columns as the values, so it is breaking.

import albedo_bytes/packed
import albedo_ext_snapcompact/generated/sql/migrations/binary_sql
import albedo_sdk/storage
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Adds the nullable columns the packed values go in.
pub fn add_columns(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(binary_sql.add_frame_png(db:))
  binary_sql.add_archive_packed(db:) |> result.replace(Nil)
}

/// Packs every row still held as text and answers how many it rewrote. Each
/// page commits alone, so an interrupted run leaves the rest for the next
/// startup. A row that does not pack exactly keeps its text, which reads as
/// before.
///
/// `writing` runs one page on the store's writer.
pub fn run(
  writing: fn(fn(sqlight.Connection) -> Result(Page, String)) ->
    Result(Page, String),
) -> Result(Int, String) {
  use frames <- result.try(pages(writing, pack_frames, 0, 0))
  use archives <- result.map(pages(writing, pack_archives, 0, 0))
  frames + archives
}

/// One page's rewritten rows, and the last row it read if it read any.
pub type Page {
  Page(rewritten: Int, last: Option(Int))
}

fn pages(
  writing: fn(fn(sqlight.Connection) -> Result(Page, String)) ->
    Result(Page, String),
  pack: fn(sqlight.Connection, Int) -> Result(Page, String),
  after: Int,
  rewritten: Int,
) -> Result(Int, String) {
  let page =
    writing(fn(db) { storage.transaction(db, fn() { pack(db, after) }) })
  case page {
    Error(error) -> Error("snapcompact storage migration failed: " <> error)
    Ok(Page(_, None)) -> Ok(rewritten)
    Ok(Page(count, Some(last))) -> pages(writing, pack, last, rewritten + count)
  }
}

fn pack_frames(db: sqlight.Connection, after: Int) -> Result(Page, String) {
  use rows <- result.try(binary_sql.frame_page(db:, after:))
  use page, row <- list.try_fold(rows, Page(0, None))
  rewrite(page, row.row_id, exact_png(row.data), fn(png) {
    binary_sql.pack_frame(db:, png: Some(png), row_id: row.row_id)
  })
}

fn pack_archives(db: sqlight.Connection, after: Int) -> Result(Page, String) {
  use rows <- result.try(binary_sql.archive_page(db:, after:))
  use page, row <- list.try_fold(rows, Page(0, None))
  rewrite(page, row.row_id, packed_text(row.text), fn(frame) {
    binary_sql.pack_archive(db:, packed: Some(frame), row_id: row.row_id)
  })
}

fn rewrite(
  page: Page,
  row_id: Int,
  value: Option(BitArray),
  write: fn(BitArray) -> Result(Nil, String),
) -> Result(Page, String) {
  case value {
    None -> Ok(Page(..page, last: Some(row_id)))
    Some(value) -> {
      use _ <- result.map(write(value))
      Page(page.rewritten + 1, Some(row_id))
    }
  }
}

/// The bytes of the base64 `data` when encoding them again gives the same
/// text.
fn exact_png(data: BitArray) -> Option(BitArray) {
  let png = bit_array.to_string(data) |> result.try(bit_array.base64_decode)
  case png {
    Ok(png) if png != <<>> ->
      case <<bit_array.base64_encode(png, True):utf8>> == data {
        True -> Some(png)
        False -> None
      }
    _ -> None
  }
}

/// The compressed frame of `text`. Text that is not UTF-8 has none, since
/// reading it back would fail.
fn packed_text(text: BitArray) -> Option(BitArray) {
  case bit_array.to_string(text) {
    Ok(text) -> packed.text(text).1
    Error(Nil) -> None
  }
}

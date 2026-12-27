import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/accounting/storage_report/sql/freelist_count.sql
pub fn freelist_count(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "PRAGMA freelist_count",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/accounting/storage_report/sql/image_totals.sql
pub type ImageTotalsRow {
  ImageTotalsRow(bytes: Int, image_count: Int)
}

/// Generated from src/albedo/records/storage/accounting/storage_report/sql/image_totals.sql
pub fn image_totals(
  db db: sqlight.Connection,
) -> Result(List(ImageTotalsRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE(SUM(octet_length(data)),0) AS INTEGER) AS bytes, COUNT(*) AS image_count FROM images",
    on: db,
    with: [],
    expecting: {
      use bytes <- decode.field(0, decode.int)
      use image_count <- decode.field(1, decode.int)
      decode.success(ImageTotalsRow(bytes:, image_count:))
    },
  )
}

/// Generated from src/albedo/records/storage/accounting/storage_report/sql/page_count.sql
pub fn page_count(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "PRAGMA page_count",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/accounting/storage_report/sql/page_size.sql
pub fn page_size(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "PRAGMA page_size",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

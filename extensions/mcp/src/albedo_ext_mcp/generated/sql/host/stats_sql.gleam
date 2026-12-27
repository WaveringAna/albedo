import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/host/stats/sql/catalogues.sql
pub type CatalogueRow {
  CatalogueRow(server: Option(String), catalogue: BitArray)
}

fn catalogue_row_decoder() -> decode.Decoder(CatalogueRow) {
  use server <- decode.field(0, decode.optional(decode.string))
  use catalogue <- decode.field(1, decode.bit_array)
  decode.success(CatalogueRow(server:, catalogue:))
}

/// Generated from src/albedo_ext_mcp/host/stats/sql/catalogues.sql
pub fn catalogues(
  db db: sqlight.Connection,
) -> Result(List(CatalogueRow), String) {
  albedo_sqlite.rows(
    "SELECT server, catalogue FROM mcp_catalogues",
    on: db,
    with: [],
    expecting: catalogue_row_decoder(),
  )
}

import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_proxy/chains/sql/chain_ending.sql
pub type ChainRow {
  ChainRow(
    id: String,
    previous: Option(String),
    profile: String,
    system: Option(String),
    fingerprint: String,
    thread: Option(String),
    input: BitArray,
    output: BitArray,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_proxy/chains/sql/outputs_named.sql
pub type OutputRow {
  OutputRow(id: String, profile: String, output: BitArray)
}

fn chain_row_decoder() -> decode.Decoder(ChainRow) {
  use id <- decode.field(0, decode.string)
  use previous <- decode.field(1, decode.optional(decode.string))
  use profile <- decode.field(2, decode.string)
  use system <- decode.field(3, decode.optional(decode.string))
  use fingerprint <- decode.field(4, decode.string)
  use thread <- decode.field(5, decode.optional(decode.string))
  use input <- decode.field(6, decode.bit_array)
  use output <- decode.field(7, decode.bit_array)
  decode.success(ChainRow(
    id:,
    previous:,
    profile:,
    system:,
    fingerprint:,
    thread:,
    input:,
    output:,
  ))
}

fn output_row_decoder() -> decode.Decoder(OutputRow) {
  use id <- decode.field(0, decode.string)
  use profile <- decode.field(1, decode.string)
  use output <- decode.field(2, decode.bit_array)
  decode.success(OutputRow(id:, profile:, output:))
}

/// Generated from src/albedo_ext_proxy/chains/sql/chain_ending.sql
pub fn chain_ending(
  db db: sqlight.Connection,
  id id: String,
  cutoff cutoff: Int,
) -> Result(List(ChainRow), String) {
  albedo_sqlite.rows(
    "WITH RECURSIVE chain(id, depth) AS ( SELECT @id, 0 UNION ALL SELECT r.previous, chain.depth + 1 FROM proxy_responses AS r JOIN chain ON r.id = chain.id WHERE r.previous IS NOT NULL AND r.last_used >= @cutoff ) SELECT r.id, r.previous, r.profile, r.system, r.fingerprint, r.thread, r.input, r.output FROM chain JOIN proxy_responses AS r ON r.id = chain.id WHERE r.last_used >= @cutoff ORDER BY chain.depth DESC",
    on: db,
    with: [sqlight.text(id), sqlight.int(cutoff)],
    expecting: chain_row_decoder(),
  )
}

/// Generated from src/albedo_ext_proxy/chains/sql/delete_unused.sql
pub fn delete_unused(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM proxy_responses WHERE last_used < @cutoff",
    on: db,
    with: [sqlight.int(cutoff)],
  )
}

/// Generated from src/albedo_ext_proxy/chains/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_proxy/chains/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS proxy_responses (\n  id TEXT PRIMARY KEY NOT NULL,\n  previous TEXT,\n  profile TEXT NOT NULL,\n  system TEXT,\n  fingerprint TEXT NOT NULL,\n  thread TEXT,\n  input BLOB NOT NULL,\n  output BLOB NOT NULL,\n  last_used INTEGER NOT NULL\n);\nCREATE INDEX IF NOT EXISTS proxy_responses_last_used\n  ON proxy_responses(last_used);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_proxy/chains/sql/insert_response.sql
pub fn insert_response(
  db db: sqlight.Connection,
  id id: String,
  previous previous: Option(String),
  profile profile: String,
  system system: Option(String),
  fingerprint fingerprint: String,
  thread thread: Option(String),
  input input: BitArray,
  output output: BitArray,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO proxy_responses( id, previous, profile, system, fingerprint, thread, input, output, last_used ) VALUES( @id, @previous, @profile, @system, @fingerprint, @thread, @input, @output, @now )",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.nullable(sqlight.text, previous),
      sqlight.text(profile),
      sqlight.nullable(sqlight.text, system),
      sqlight.text(fingerprint),
      sqlight.nullable(sqlight.text, thread),
      sqlight.blob(input),
      sqlight.blob(output),
      sqlight.int(now),
    ],
  )
}

/// Generated from src/albedo_ext_proxy/chains/sql/outputs_named.sql
pub fn outputs_named(
  db db: sqlight.Connection,
  ids ids: String,
  cutoff cutoff: Int,
) -> Result(List(OutputRow), String) {
  albedo_sqlite.rows(
    "SELECT id, profile, output FROM proxy_responses WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) AND last_used >= @cutoff",
    on: db,
    with: [sqlight.text(ids), sqlight.int(cutoff)],
    expecting: output_row_decoder(),
  )
}

/// Generated from src/albedo_ext_proxy/chains/sql/touch_responses.sql
pub fn touch_responses(
  db db: sqlight.Connection,
  now now: Int,
  ids ids: String,
  stale stale: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE proxy_responses SET last_used = @now WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) AND last_used < @stale",
    on: db,
    with: [sqlight.int(now), sqlight.text(ids), sqlight.int(stale)],
  )
}

import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_ask/vectors/sql/placed.sql
pub type PlacedRow {
  PlacedRow(records: Option(BitArray), count: Int, last: Option(String))
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_ask/vectors/sql/progress.sql
pub type ProgressRow {
  ProgressRow(id: Int, low: Int, high: Int)
}

fn placed_row_decoder() -> decode.Decoder(PlacedRow) {
  use records <- decode.field(0, decode.optional(decode.bit_array))
  use count <- decode.field(1, decode.int)
  use last <- decode.field(2, decode.optional(decode.string))
  decode.success(PlacedRow(records:, count:, last:))
}

fn progress_row_decoder() -> decode.Decoder(ProgressRow) {
  use id <- decode.field(0, decode.int)
  use low <- decode.field(1, decode.int)
  use high <- decode.field(2, decode.int)
  decode.success(ProgressRow(id:, low:, high:))
}

/// Generated from src/albedo_ext_ask/vectors/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  low low: Int,
  high high: Int,
  id id: Int,
  was_low was_low: Int,
  was_high was_high: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE ask_sessions SET low=@low, high=@high WHERE id=@id AND low=@was_low AND high=@was_high RETURNING id",
    on: db,
    with: [
      sqlight.int(low),
      sqlight.int(high),
      sqlight.int(id),
      sqlight.int(was_low),
      sqlight.int(was_high),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/begin_session.sql
pub fn begin_session(
  db db: sqlight.Connection,
  session session: String,
  profile profile: String,
  model model: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO ask_sessions(session, profile, model, low, high) VALUES(@session, @profile, @model, @seq, @seq) ON CONFLICT(session) DO NOTHING",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(profile),
      sqlight.text(model),
      sqlight.int(seq),
    ],
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/cut_places.sql
pub fn cut_places(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM ask_places WHERE ask_session=(SELECT id FROM ask_sessions WHERE session=@session) AND seq>@seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/cut_progress.sql
pub fn cut_progress(
  db db: sqlight.Connection,
  seq seq: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE ask_sessions SET low=min(low, @seq), high=min(high, @seq) WHERE session=@session",
    on: db,
    with: [sqlight.int(seq), sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/delete_dropped_places.sql
pub fn delete_dropped_places(
  db db: sqlight.Connection,
  ask_session ask_session: Int,
  page page: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "DELETE FROM ask_places WHERE ask_session=@ask_session AND seq<=( SELECT max(seq) FROM ( SELECT seq FROM ask_places WHERE ask_session=@ask_session ORDER BY seq LIMIT @page ) ) RETURNING seq",
    on: db,
    with: [sqlight.int(ask_session), sqlight.int(page)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/dropped.sql
pub fn dropped(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT id FROM ask_dropped LIMIT 1",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/forget_dropped.sql
pub fn forget_dropped(
  db db: sqlight.Connection,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM ask_dropped WHERE id=@id", on: db, with: [
    sqlight.int(id),
  ])
}

/// Generated from src/albedo_ext_ask/vectors/sql/held.sql
pub fn held(
  db db: sqlight.Connection,
  hashes hashes: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT hash FROM ask_vectors WHERE hash IN (SELECT unhex(value) FROM json_each(@hashes))",
    on: db,
    with: [sqlight.text(hashes)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_ask/vectors/sql/initialise_schema.sql",
      "-- A session whose transcript has vectors, or is getting them. Rows after `low`\n-- through `high` have theirs. The ID is never used again, so places a deleted\n-- session left are not taken for another's.\nCREATE TABLE IF NOT EXISTS ask_sessions (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  session TEXT NOT NULL UNIQUE REFERENCES sessions(id) ON DELETE CASCADE,\n  profile TEXT NOT NULL,\n  model TEXT NOT NULL,\n  low INTEGER NOT NULL,\n  high INTEGER NOT NULL\n);\n-- One vector per distinct text and model, which `hash` covers both of.\nCREATE TABLE IF NOT EXISTS ask_vectors (\n  id INTEGER PRIMARY KEY,\n  hash BLOB NOT NULL UNIQUE,\n  places INTEGER NOT NULL DEFAULT 0,\n  vector BLOB NOT NULL\n);\nCREATE TABLE IF NOT EXISTS ask_places (\n  ask_session INTEGER NOT NULL,\n  seq INTEGER NOT NULL,\n  line INTEGER NOT NULL,\n  vector_id INTEGER NOT NULL,\n  PRIMARY KEY(ask_session, seq, line)\n) WITHOUT ROWID;\n-- Sessions whose places are still to be deleted, a few at a time.\nCREATE TABLE IF NOT EXISTS ask_dropped (id INTEGER PRIMARY KEY);\nCREATE TRIGGER IF NOT EXISTS ask_sessions_drop AFTER DELETE ON ask_sessions\nBEGIN\n  INSERT INTO ask_dropped(id) VALUES(OLD.id);\nEND;\nCREATE TRIGGER IF NOT EXISTS ask_places_add AFTER INSERT ON ask_places\nBEGIN\n  UPDATE ask_vectors SET places=places+1 WHERE id=NEW.vector_id;\nEND;\nCREATE TRIGGER IF NOT EXISTS ask_places_remove AFTER DELETE ON ask_places\nBEGIN\n  UPDATE ask_vectors SET places=places-1 WHERE id=OLD.vector_id;\n  DELETE FROM ask_vectors WHERE id=OLD.vector_id AND places=0;\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/insert_places.sql
pub fn insert_places(
  db db: sqlight.Connection,
  ask_session ask_session: Int,
  places places: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO ask_places(ask_session, seq, line, vector_id) SELECT @ask_session, place.value->>0, place.value->>1, ask_vectors.id FROM json_each(@places) AS place JOIN ask_vectors ON ask_vectors.hash=unhex(place.value->>2)",
    on: db,
    with: [sqlight.int(ask_session), sqlight.text(places)],
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/insert_vectors.sql
pub fn insert_vectors(
  db db: sqlight.Connection,
  vectors vectors: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO ask_vectors(hash, vector) SELECT unhex(value->>0), unhex(value->>1) FROM json_each(@vectors) WHERE true ON CONFLICT(hash) DO NOTHING",
    on: db,
    with: [sqlight.text(vectors)],
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/placed.sql
pub fn placed(
  db db: sqlight.Connection,
  ask_session ask_session: Int,
  seq seq: Int,
  line line: Int,
  page page: Int,
) -> Result(List(PlacedRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(group_concat(place || vector, '') AS BLOB) AS records, count(*) AS count, max(place) AS last FROM ( SELECT printf('%016d%08d', ask_places.seq, ask_places.line) AS place, ask_vectors.vector FROM ask_places JOIN ask_vectors ON ask_vectors.id=ask_places.vector_id WHERE ask_places.ask_session=@ask_session AND (ask_places.seq, ask_places.line) > (@seq, @line) ORDER BY ask_places.seq, ask_places.line LIMIT @page )",
    on: db,
    with: [
      sqlight.int(ask_session),
      sqlight.int(seq),
      sqlight.int(line),
      sqlight.int(page),
    ],
    expecting: placed_row_decoder(),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/progress.sql
pub fn progress(
  db db: sqlight.Connection,
  session session: String,
  profile profile: String,
  model model: String,
) -> Result(List(ProgressRow), String) {
  albedo_sqlite.rows(
    "SELECT id, low, high FROM ask_sessions WHERE session=@session AND profile=@profile AND model=@model",
    on: db,
    with: [sqlight.text(session), sqlight.text(profile), sqlight.text(model)],
    expecting: progress_row_decoder(),
  )
}

/// Generated from src/albedo_ext_ask/vectors/sql/retire_others.sql
pub fn retire_others(
  db db: sqlight.Connection,
  profile profile: String,
  model model: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM ask_sessions WHERE profile<>@profile OR model<>@model",
    on: db,
    with: [sqlight.text(profile), sqlight.text(model)],
  )
}

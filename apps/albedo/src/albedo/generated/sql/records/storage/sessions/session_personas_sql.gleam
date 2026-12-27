import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/bind_snapshot.sql
pub fn bind_snapshot(
  db db: sqlight.Connection,
  snapshot snapshot: Option(String),
  metadata metadata: Option(String),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET persona_snapshot = :snapshot, persona_metadata = :metadata WHERE id = :session",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, snapshot),
      sqlight.nullable(sqlight.text, metadata),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/copy_boundaries.sql
pub fn copy_boundaries(
  db db: sqlight.Connection,
  source source: String,
  checkpoint checkpoint: Int,
  target target: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "WITH source_rows AS ( SELECT seq,ROW_NUMBER() OVER (ORDER BY seq) AS ordinal FROM transcript WHERE session = :source AND seq <= :checkpoint ),target_rows AS ( SELECT seq,ROW_NUMBER() OVER (ORDER BY seq) AS ordinal FROM transcript WHERE session = :target ) INSERT INTO session_personas(session,seq,snapshot,metadata) SELECT :target,t.seq,p.snapshot,p.metadata FROM session_personas p JOIN source_rows s ON s.seq=p.seq JOIN target_rows t ON t.ordinal=s.ordinal WHERE p.session = :source AND p.seq > 0",
    on: db,
    with: [sqlight.text(source), sqlight.int(checkpoint), sqlight.text(target)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/copy_current.sql
pub fn copy_current(
  db db: sqlight.Connection,
  source source: String,
  checkpoint checkpoint: Int,
  target target: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET (persona_snapshot,persona_metadata) = ( SELECT snapshot,metadata FROM session_personas WHERE session = :source AND seq <= :checkpoint ORDER BY seq DESC LIMIT 1 ) WHERE id = :target",
    on: db,
    with: [sqlight.text(source), sqlight.int(checkpoint), sqlight.text(target)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/copy_initial.sql
pub fn copy_initial(
  db db: sqlight.Connection,
  target target: String,
  source source: String,
  checkpoint checkpoint: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_personas(session,seq,snapshot,metadata) SELECT :target,0,snapshot,metadata FROM session_personas WHERE session = :source AND seq < COALESCE(( SELECT MIN(seq) FROM transcript WHERE session = :source AND seq <= :checkpoint ),1) ORDER BY seq DESC LIMIT 1",
    on: db,
    with: [sqlight.text(target), sqlight.text(source), sqlight.int(checkpoint)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/delete_after.sql
pub fn delete_after(
  db db: sqlight.Connection,
  session session: String,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_personas WHERE session = :session AND seq > :through",
    on: db,
    with: [sqlight.text(session), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/delete_for_session.sql
pub fn delete_for_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_personas WHERE session = :session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/sessions/session_personas/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS session_personas(\n  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n  seq INTEGER NOT NULL,\n  snapshot TEXT,\n  metadata TEXT,\n  PRIMARY KEY(session,seq)\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/read_legacy_compaction.sql
pub fn read_legacy_compaction(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(CASE WHEN json_valid(persona_metadata) AND json_type(persona_metadata, '$.id') = 'text' AND json_valid(persona_snapshot) AND json_type(persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_compaction FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/read_metadata.sql
pub fn read_metadata(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT persona_metadata FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/read_snapshot.sql
pub fn read_snapshot(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT persona_snapshot FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/record_switch.sql
pub fn record_switch(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_personas(session,seq,snapshot,metadata) SELECT id,(SELECT MAX(seq) FROM transcript WHERE session = :session),persona_snapshot,persona_metadata FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/restore_snapshot.sql
pub fn restore_snapshot(
  db db: sqlight.Connection,
  snapshot snapshot: Option(String),
  metadata metadata: Option(String),
  increment increment: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET persona_snapshot = :snapshot, persona_metadata = :metadata, config_revision = config_revision + :increment WHERE id = :session",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, snapshot),
      sqlight.nullable(sqlight.text, metadata),
      sqlight.int(increment),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/rewind_target.sql
pub type RewindTargetRow {
  RewindTargetRow(
    snapshot: Option(String),
    metadata: Option(String),
    changed: Int,
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/rewind_target.sql
pub fn rewind_target(
  db db: sqlight.Connection,
  session session: String,
  through through: Int,
) -> Result(List(RewindTargetRow), String) {
  albedo_sqlite.rows(
    "SELECT p.snapshot,p.metadata,s.persona_snapshot IS NOT p.snapshot AS changed FROM session_personas p JOIN sessions s ON s.id=p.session WHERE p.session = :session AND p.seq <= :through ORDER BY p.seq DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.int(through)],
    expecting: {
      use snapshot <- decode.field(0, decode.optional(decode.string))
      use metadata <- decode.field(1, decode.optional(decode.string))
      use changed <- decode.field(2, decode.int)
      decode.success(RewindTargetRow(snapshot:, metadata:, changed:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_personas/sql/seed.sql
pub fn seed(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_personas(session,seq,snapshot,metadata) SELECT id,0,persona_snapshot,persona_metadata FROM sessions WHERE id = :session AND NOT EXISTS(SELECT 1 FROM session_personas WHERE session = :session)",
    on: db,
    with: [sqlight.text(session)],
  )
}

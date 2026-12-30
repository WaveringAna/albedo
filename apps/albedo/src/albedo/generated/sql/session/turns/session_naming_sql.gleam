import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/session/turns/session_naming/sql/claim_initial_title.sql
pub fn claim_initial_title(
  db db: sqlight.Connection,
  idle idle: Int,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET auto_title_attempted=CASE WHEN CAST(@idle AS INTEGER)=1 AND COALESCE(name,'')='' AND title_by_model=0 AND started_by IS NULL AND NOT EXISTS(SELECT 1 FROM session_family WHERE session=sessions.id) THEN 2 ELSE 1 END WHERE id=@session AND auto_title_attempted=0 RETURNING CAST(auto_title_attempted=2 AS INTEGER) AS pending",
    on: db,
    with: [sqlight.int(idle), sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/session/turns/session_naming/sql/context.sql
pub fn context(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload AS payload FROM submission_events WHERE session=? AND length(payload)<=65536 ORDER BY seq DESC LIMIT 8",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/session/turns/session_naming/sql/initial_title_pending.sql
pub fn initial_title_pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST((auto_title_attempted=2 AND COALESCE(name,'')='' AND title_by_model=0 AND started_by IS NULL AND NOT EXISTS(SELECT 1 FROM session_family WHERE session=sessions.id)) AS INTEGER) AS pending FROM sessions WHERE id=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/session/turns/session_naming/sql/recent_transcript_payloads.sql
pub fn recent_transcript_payloads(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT CAST(body AS BLOB) AS payload FROM transcript_contents WHERE session=? AND COALESCE(raw_bytes,length(payload))<=32768 ORDER BY seq DESC LIMIT 16",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/session/turns/session_naming/sql/settle_initial_title.sql
pub fn settle_initial_title(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET auto_title_attempted=1 WHERE id=@session AND auto_title_attempted!=1",
    on: db,
    with: [sqlight.text(session)],
  )
}

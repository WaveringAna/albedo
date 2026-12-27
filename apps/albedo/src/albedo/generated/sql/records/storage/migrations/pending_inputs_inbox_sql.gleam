import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/claim_delivery.sql
pub fn claim_delivery(
  db db: sqlight.Connection,
  scope scope: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET delivery_owner = 'mail' WHERE delivery_owner = 'input' AND (@scope = '' OR recipient IN (SELECT value FROM json_each(NULLIF(@scope, ''))))",
    on: db,
    with: [sqlight.text(scope)],
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/clear_waiting_inputs.sql
pub fn clear_waiting_inputs(
  db db: sqlight.Connection,
  scope scope: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM pending_inputs WHERE (@scope = '' OR session IN (SELECT value FROM json_each(NULLIF(@scope, ''))))",
    on: db,
    with: [sqlight.text(scope)],
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/create_letter.sql
pub fn create_letter(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  kind kind: String,
  body body: String,
  accepted_at accepted_at: Int,
  display display: Option(String),
  payload payload: Option(BitArray),
  delivery delivery: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO mail(id, recipient, sender_name, kind, body, created_at, display, payload, deliver) VALUES (@id, @session, 'you', @kind, @body, @accepted_at, @display, @payload, @delivery)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(kind),
      sqlight.text(body),
      sqlight.int(accepted_at),
      sqlight.nullable(sqlight.text, display),
      sqlight.nullable(sqlight.blob, payload),
      sqlight.text(delivery),
    ],
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/move_existing_letter.sql
pub fn move_existing_letter(
  db db: sqlight.Connection,
  display display: Option(String),
  payload payload: Option(BitArray),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET display=@display,payload=@payload,delivery_owner='mail' WHERE id=@id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, display),
      sqlight.nullable(sqlight.blob, payload),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/queue_positions.sql
pub fn queue_positions(
  db db: sqlight.Connection,
  scope scope: String,
  include_unpositioned include_unpositioned: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "WITH arrivals AS ( SELECT m.id, m.recipient, p.seq, CASE WHEN p.seq IS NULL THEN m.created_at ELSE MAX(m.created_at) OVER ( PARTITION BY m.recipient, p.seq IS NULL ORDER BY p.seq ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW ) END AS arrival FROM mail m LEFT JOIN pending_inputs p ON p.operation_id=m.id AND p.session=m.recipient WHERE m.delivered_at IS NULL AND m.dropped_at IS NULL AND (@scope = '' OR m.recipient IN (SELECT value FROM json_each(NULLIF(@scope, '')))) AND (m.recipient IN (SELECT session FROM pending_inputs) OR (@include_unpositioned = 'yes' AND m.recipient IN ( SELECT recipient FROM mail WHERE delivered_at IS NULL AND dropped_at IS NULL AND position=0 ))) ), positions AS ( SELECT id, ROW_NUMBER() OVER ( PARTITION BY recipient ORDER BY arrival, seq IS NOT NULL, seq, id ) AS position FROM arrivals ) UPDATE mail SET position=positions.position FROM positions WHERE mail.id=positions.id",
    on: db,
    with: [sqlight.text(scope), sqlight.text(include_unpositioned)],
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/waiting_inputs.sql
pub type WaitingInputsRow {
  WaitingInputsRow(
    id: String,
    session: String,
    payload: BitArray,
    accepted_at: Int,
    stored: Int,
  )
}

/// Generated from src/albedo/records/storage/migrations/pending_inputs_inbox/sql/waiting_inputs.sql
pub fn waiting_inputs(
  db db: sqlight.Connection,
  scope scope: String,
) -> Result(List(WaitingInputsRow), String) {
  albedo_sqlite.rows(
    "SELECT p.operation_id AS id, p.session, p.payload, p.accepted_at, CAST(EXISTS(SELECT 1 FROM mail m WHERE m.id = p.operation_id) AS INTEGER) AS stored FROM pending_inputs p WHERE (@scope = '' OR p.session IN (SELECT value FROM json_each(NULLIF(@scope, '')))) ORDER BY p.seq",
    on: db,
    with: [sqlight.text(scope)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use session <- decode.field(1, decode.string)
      use payload <- decode.field(2, decode.bit_array)
      use accepted_at <- decode.field(3, decode.int)
      use stored <- decode.field(4, decode.int)
      decode.success(WaitingInputsRow(
        id:,
        session:,
        payload:,
        accepted_at:,
        stored:,
      ))
    },
  )
}

import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_configuration/sql/choices_in.sql
///   src/albedo/records/storage/sessions/session_configuration/sql/selection_in.sql
pub type SelectionChoiceRow {
  SelectionChoiceRow(
    kind: String,
    candidate: String,
    preference_key: String,
    enabled: Int,
  )
}

fn selection_choice_row_decoder() -> decode.Decoder(SelectionChoiceRow) {
  use kind <- decode.field(0, decode.string)
  use candidate <- decode.field(1, decode.string)
  use preference_key <- decode.field(2, decode.string)
  use enabled <- decode.field(3, decode.int)
  decode.success(SelectionChoiceRow(
    kind:,
    candidate:,
    preference_key:,
    enabled:,
  ))
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/choices_in.sql
pub fn choices_in(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(SelectionChoiceRow), String) {
  albedo_sqlite.rows(
    "SELECT kind,candidate,preference_key,enabled FROM session_selection WHERE session=@session UNION ALL SELECT 'extensions',name,name,enabled FROM session_extensions WHERE session=@session ORDER BY 1,2,3",
    on: db,
    with: [sqlight.text(session)],
    expecting: selection_choice_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/clear_extension_choices.sql
pub fn clear_extension_choices(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_extensions WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/clear_selection_choices.sql
pub fn clear_selection_choices(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_selection WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/commit_in.sql
pub fn commit_in(
  db db: sqlight.Connection,
  param param: String,
  session session: String,
  param_2 param_2: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET provider=? WHERE session=? AND provider IS NULL AND ?<>''",
    on: db,
    with: [sqlight.text(param), sqlight.text(session), sqlight.text(param_2)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/context_window.sql
pub fn context_window(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT context_window FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/create_configuration_tables.sql
pub fn create_configuration_tables(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/sessions/session_configuration/sql/create_configuration_tables.sql",
      "CREATE TABLE IF NOT EXISTS session_visits(id TEXT PRIMARY KEY,session_id TEXT NOT NULL,opens INTEGER NOT NULL,created_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS session_visits_expiry ON session_visits(created_at); CREATE TABLE IF NOT EXISTS session_selection(session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,kind TEXT NOT NULL,candidate TEXT NOT NULL,preference_key TEXT NOT NULL,enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),PRIMARY KEY(session,kind,candidate)); CREATE UNIQUE INDEX IF NOT EXISTS session_selection_preference ON session_selection(session,kind,preference_key);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/increment_open_count.sql
pub fn increment_open_count(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET opens=opens+1 WHERE id=? RETURNING opens",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/insert_extension_choice.sql
pub fn insert_extension_choice(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  enabled enabled: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_extensions(session,name,enabled) VALUES(@session,@name,@enabled)",
    on: db,
    with: [sqlight.text(session), sqlight.text(name), sqlight.int(enabled)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/insert_selection_choice.sql
pub fn insert_selection_choice(
  db db: sqlight.Connection,
  session session: String,
  kind kind: String,
  candidate candidate: String,
  preference_key preference_key: String,
  enabled enabled: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_selection(session,kind,candidate,preference_key,enabled) VALUES(@session,@kind,@candidate,@preference_key,@enabled)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(kind),
      sqlight.text(candidate),
      sqlight.text(preference_key),
      sqlight.int(enabled),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/live_output.sql
pub fn live_output(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT live_output FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/move_pin.sql
pub type MovePinRow {
  MovePinRow(pin: String, row_order: Int)
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/move_pin.sql
pub fn move_pin(db db: sqlight.Connection) -> Result(List(MovePinRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS pin, COALESCE(pin_order,-1) AS row_order FROM sessions WHERE pinned=1 ORDER BY pin_order,id",
    on: db,
    with: [],
    expecting: {
      use pin <- decode.field(0, decode.string)
      use row_order <- decode.field(1, decode.int)
      decode.success(MovePinRow(pin:, row_order:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/next_pin_order.sql
pub fn next_pin_order(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(MAX(pin_order),-1)+1 FROM sessions",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/prune_visit_receipts.sql
pub fn prune_visit_receipts(
  db db: sqlight.Connection,
  created_at created_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_visits WHERE id IN (SELECT id FROM session_visits WHERE created_at<? ORDER BY created_at LIMIT 128)",
    on: db,
    with: [sqlight.int(created_at)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/read_in.sql
pub type ReadInRow {
  ReadInRow(
    name: Option(String),
    automatic_name: String,
    workspace: String,
    provider: String,
    model: String,
    effort: Option(String),
    tier: Option(String),
    revision: Int,
    pinned: Int,
    pin_order: Option(Int),
    archived: Int,
    opens: Int,
    context_window: Option(Int),
    fast: Int,
    cyber_access: Option(String),
    live_output: Option(String),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/read_in.sql
pub fn read_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(ReadInRow), String) {
  albedo_sqlite.rows(
    "SELECT name AS name, title AS automatic_name, COALESCE(desired_workspace,cwd) AS workspace, COALESCE(provider,'') AS provider, model AS model, effort AS effort, tier AS tier, config_revision AS revision, pinned AS pinned, pin_order AS pin_order, archived AS archived, opens AS opens, context_window AS context_window, fast AS fast, cyber_access AS cyber_access, live_output AS live_output FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use name <- decode.field(0, decode.optional(decode.string))
      use automatic_name <- decode.field(1, decode.string)
      use workspace <- decode.field(2, decode.string)
      use provider <- decode.field(3, decode.string)
      use model <- decode.field(4, decode.string)
      use effort <- decode.field(5, decode.optional(decode.string))
      use tier <- decode.field(6, decode.optional(decode.string))
      use revision <- decode.field(7, decode.int)
      use pinned <- decode.field(8, decode.int)
      use pin_order <- decode.field(9, decode.optional(decode.int))
      use archived <- decode.field(10, decode.int)
      use opens <- decode.field(11, decode.int)
      use context_window <- decode.field(12, decode.optional(decode.int))
      use fast <- decode.field(13, decode.int)
      use cyber_access <- decode.field(14, decode.optional(decode.string))
      use live_output <- decode.field(15, decode.optional(decode.string))
      decode.success(ReadInRow(
        name:,
        automatic_name:,
        workspace:,
        provider:,
        model:,
        effort:,
        tier:,
        revision:,
        pinned:,
        pin_order:,
        archived:,
        opens:,
        context_window:,
        fast:,
        cyber_access:,
        live_output:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/record_visit_receipt.sql
pub fn record_visit_receipt(
  db db: sqlight.Connection,
  id id: Option(String),
  session_id session_id: String,
  opens opens: Int,
  created_at created_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_visits(id,session_id,opens,created_at) VALUES(?,?,?,?)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session_id),
      sqlight.int(opens),
      sqlight.int(created_at),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/save_configuration.sql
pub fn save_configuration(
  db db: sqlight.Connection,
  name name: Option(String),
  provider provider: Option(String),
  model model: String,
  protocol protocol: String,
  effort effort: Option(String),
  tier tier: Option(String),
  fast fast: Int,
  cyber_access cyber_access: Option(String),
  context_window context_window: Option(Int),
  live_output live_output: Option(String),
  pinned pinned: Int,
  pin_order pin_order: Option(Int),
  archived archived: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET name=@name,provider=@provider,model=@model,protocol=@protocol,effort=@effort,tier=@tier,fast=@fast,cyber_access=@cyber_access,context_window=@context_window,live_output=@live_output,pinned=@pinned,pin_order=@pin_order,archived=@archived,config_revision=config_revision+1 WHERE id=@session",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, name),
      sqlight.nullable(sqlight.text, provider),
      sqlight.text(model),
      sqlight.text(protocol),
      sqlight.nullable(sqlight.text, effort),
      sqlight.nullable(sqlight.text, tier),
      sqlight.int(fast),
      sqlight.nullable(sqlight.text, cyber_access),
      sqlight.nullable(sqlight.int, context_window),
      sqlight.nullable(sqlight.text, live_output),
      sqlight.int(pinned),
      sqlight.nullable(sqlight.int, pin_order),
      sqlight.int(archived),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/save_context_window_in.sql
pub fn save_context_window_in(
  db db: sqlight.Connection,
  context_window context_window: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET context_window=? WHERE id=?",
    on: db,
    with: [sqlight.nullable(sqlight.int, context_window), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/selection_in.sql
pub fn selection_in(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(SelectionChoiceRow), String) {
  albedo_sqlite.rows(
    "SELECT kind,candidate,preference_key,enabled FROM session_selection WHERE session=@session UNION ALL SELECT 'extensions',name,name,enabled FROM session_extensions WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: selection_choice_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/set_pin_order.sql
pub fn set_pin_order(
  db db: sqlight.Connection,
  pin_order pin_order: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE sessions SET pin_order=? WHERE id=?", on: db, with: [
    sqlight.nullable(sqlight.int, pin_order),
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/upgrade_sessions.sql
pub fn upgrade_sessions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/sessions/session_configuration/sql/upgrade_sessions.sql",
      #("sessions", [
        #(
          "pinned",
          "ALTER TABLE sessions ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1));",
        ),
        #("pin_order", "ALTER TABLE sessions ADD COLUMN pin_order INTEGER;"),
        #(
          "archived",
          "ALTER TABLE sessions ADD COLUMN archived INTEGER NOT NULL DEFAULT 0 CHECK(archived IN (0,1));",
        ),
        #(
          "opens",
          "ALTER TABLE sessions ADD COLUMN opens INTEGER NOT NULL DEFAULT 0 CHECK(opens >= 0);",
        ),
        #(
          "cyber_access",
          "ALTER TABLE sessions ADD COLUMN cyber_access TEXT CHECK(cyber_access IS NULL OR cyber_access = 'daybreak_blue');",
        ),
        #(
          "live_output",
          "ALTER TABLE sessions ADD COLUMN live_output TEXT CHECK(live_output IS NULL OR live_output IN ('stream','capped','off'));",
        ),
        #("tier", "ALTER TABLE sessions ADD COLUMN tier TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/visit.sql
pub type VisitRow {
  VisitRow(session_id: String, opens: Int)
}

/// Generated from src/albedo/records/storage/sessions/session_configuration/sql/visit.sql
pub fn visit(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(VisitRow), String) {
  albedo_sqlite.rows(
    "SELECT session_id,opens FROM session_visits WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use session_id <- decode.field(0, decode.string)
      use opens <- decode.field(1, decode.int)
      decode.success(VisitRow(session_id:, opens:))
    },
  )
}

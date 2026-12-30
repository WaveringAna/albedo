import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/bounce_closed.sql
pub type BouncedRow {
  BouncedRow(id: String, sender: Option(String), kind: String, preview: String)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/crossed.sql
pub type CrossedRow {
  CrossedRow(
    req_created: Option(Int),
    req_delivered: Option(Int),
    reply_created: Option(Int),
    reply_delivered: Option(Int),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/recipients.sql
pub type DispatchRow {
  DispatchRow(recipient: String, count: Int, oldest: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/awaiting_elsewhere.sql
///   src/albedo/records/storage/mail/sql/owed_elsewhere.sql
pub type RemoteRequestRow {
  RemoteRequestRow(
    id: String,
    session: String,
    preview: String,
    created_at: Int,
    name: String,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/awaiting_counts.sql
///   src/albedo/records/storage/mail/sql/owed_counts.sql
pub type SessionCountRow {
  SessionCountRow(session: String, count: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/filed_delivered.sql
///   src/albedo/records/storage/mail/sql/filed_pending.sql
///   src/albedo/records/storage/mail/sql/queued_statuses.sql
///   src/albedo/records/storage/mail/sql/statuses.sql
pub type StatusRow {
  StatusRow(
    id: String,
    recipient: String,
    created_at: Int,
    delivered_at: Option(Int),
    dropped_at: Option(Int),
    attempts: Int,
    last_error: Option(String),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/mail/sql/queue_page.sql
///   src/albedo/records/storage/mail/sql/queue_selected.sql
pub type WaitingRow {
  WaitingRow(
    id: String,
    recipient: String,
    sender: Option(String),
    sender_name: String,
    kind: String,
    body: String,
    created_at: Int,
    failure: Option(String),
    detail: Option(String),
    display: Option(String),
    payload: Option(BitArray),
    deliver: String,
    position: Int,
    attempts: Int,
    last_error: Option(String),
  )
}

fn bounced_row_decoder() -> decode.Decoder(BouncedRow) {
  use id <- decode.field(0, decode.string)
  use sender <- decode.field(1, decode.optional(decode.string))
  use kind <- decode.field(2, decode.string)
  use preview <- decode.field(3, decode.string)
  decode.success(BouncedRow(id:, sender:, kind:, preview:))
}

fn crossed_row_decoder() -> decode.Decoder(CrossedRow) {
  use req_created <- decode.field(0, decode.optional(decode.int))
  use req_delivered <- decode.field(1, decode.optional(decode.int))
  use reply_created <- decode.field(2, decode.optional(decode.int))
  use reply_delivered <- decode.field(3, decode.optional(decode.int))
  decode.success(CrossedRow(
    req_created:,
    req_delivered:,
    reply_created:,
    reply_delivered:,
  ))
}

fn dispatch_row_decoder() -> decode.Decoder(DispatchRow) {
  use recipient <- decode.field(0, decode.string)
  use count <- decode.field(1, decode.int)
  use oldest <- decode.field(2, decode.int)
  decode.success(DispatchRow(recipient:, count:, oldest:))
}

fn remote_request_row_decoder() -> decode.Decoder(RemoteRequestRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use preview <- decode.field(2, decode.string)
  use created_at <- decode.field(3, decode.int)
  use name <- decode.field(4, decode.string)
  decode.success(RemoteRequestRow(id:, session:, preview:, created_at:, name:))
}

fn session_count_row_decoder() -> decode.Decoder(SessionCountRow) {
  use session <- decode.field(0, decode.string)
  use count <- decode.field(1, decode.int)
  decode.success(SessionCountRow(session:, count:))
}

fn status_row_decoder() -> decode.Decoder(StatusRow) {
  use id <- decode.field(0, decode.string)
  use recipient <- decode.field(1, decode.string)
  use created_at <- decode.field(2, decode.int)
  use delivered_at <- decode.field(3, decode.optional(decode.int))
  use dropped_at <- decode.field(4, decode.optional(decode.int))
  use attempts <- decode.field(5, decode.int)
  use last_error <- decode.field(6, decode.optional(decode.string))
  decode.success(StatusRow(
    id:,
    recipient:,
    created_at:,
    delivered_at:,
    dropped_at:,
    attempts:,
    last_error:,
  ))
}

fn waiting_row_decoder() -> decode.Decoder(WaitingRow) {
  use id <- decode.field(0, decode.string)
  use recipient <- decode.field(1, decode.string)
  use sender <- decode.field(2, decode.optional(decode.string))
  use sender_name <- decode.field(3, decode.string)
  use kind <- decode.field(4, decode.string)
  use body <- decode.field(5, decode.string)
  use created_at <- decode.field(6, decode.int)
  use failure <- decode.field(7, decode.optional(decode.string))
  use detail <- decode.field(8, decode.optional(decode.string))
  use display <- decode.field(9, decode.optional(decode.string))
  use payload <- decode.field(10, decode.optional(decode.bit_array))
  use deliver <- decode.field(11, decode.string)
  use position <- decode.field(12, decode.int)
  use attempts <- decode.field(13, decode.int)
  use last_error <- decode.field(14, decode.optional(decode.string))
  decode.success(WaitingRow(
    id:,
    recipient:,
    sender:,
    sender_name:,
    kind:,
    body:,
    created_at:,
    failure:,
    detail:,
    display:,
    payload:,
    deliver:,
    position:,
    attempts:,
    last_error:,
  ))
}

/// Generated from src/albedo/records/storage/mail/sql/active_holds.sql
pub type ActiveHoldsRow {
  ActiveHoldsRow(id: String, held_until: Int)
}

/// Generated from src/albedo/records/storage/mail/sql/active_holds.sql
pub fn active_holds(
  db db: sqlight.Connection,
  recipient recipient: String,
  now now: Int,
) -> Result(List(ActiveHoldsRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, held_until AS held_until FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL AND kind != 'event' AND held_until > @now",
    on: db,
    with: [sqlight.text(recipient), sqlight.int(now)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use held_until <- decode.field(1, decode.int)
      decode.success(ActiveHoldsRow(id:, held_until:))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/arrange.sql
pub fn arrange(
  db db: sqlight.Connection,
  position position: Int,
  id id: String,
  recipient recipient: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET position = @position WHERE id = @id AND recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.int(position), sqlight.text(id), sqlight.text(recipient)],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/arrangement.sql
pub fn arrangement(
  db db: sqlight.Connection,
  recipient recipient: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL ORDER BY position, created_at, id",
    on: db,
    with: [sqlight.text(recipient)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/awaiting_counts.sql
pub fn awaiting_counts(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(SessionCountRow), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (SELECT value FROM json_each(CAST(@ids AS TEXT))), pairs AS ( SELECT m.sender AS session, m.recipient AS target, MAX(CASE WHEN m.kind IN ('task', 'request') THEN 1 ELSE 0 END) AS has_request, MAX(CASE WHEN m.kind IN ('task', 'request') OR f.session IS NOT NULL THEN m.delivered_at END) AS asked FROM mail m LEFT JOIN session_family f ON f.session = m.recipient AND f.parent = m.sender WHERE m.sender IN (SELECT id FROM selected) AND m.delivered_at IS NOT NULL AND m.kind IN ('task', 'request', 'message') GROUP BY m.sender, m.recipient HAVING has_request = 1 ), open AS ( SELECT p.session FROM pairs p WHERE p.asked IS NOT NULL AND NOT EXISTS ( SELECT 1 FROM mail r WHERE r.recipient = p.session AND r.sender = p.target AND r.created_at >= p.asked ) UNION ALL SELECT session FROM ( SELECT session, recipient, id, created_at FROM ( SELECT o.sender AS session, o.recipient, o.peer, o.id, o.created_at, o.bounced_at, ROW_NUMBER() OVER ( PARTITION BY o.sender, o.recipient ORDER BY o.created_at DESC, o.id DESC ) AS latest FROM mail_outbox o WHERE o.sender IN (SELECT id FROM selected) AND o.kind = 'request' AND o.direction = 'push' AND substr(o.recipient, 65, 1) = '~' AND o.peer = 'iroh://' || substr(o.recipient, 1, 64) || '/' ) q WHERE latest = 1 AND bounced_at IS NULL AND NOT EXISTS ( SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient = q.session AND m.sender IS NULL AND r.sender = q.recipient AND r.peer = q.peer AND m.created_at >= q.created_at ) ) ) SELECT session AS session, CAST(COUNT(*) AS INTEGER) AS count FROM open GROUP BY session",
    on: db,
    with: [sqlight.text(ids)],
    expecting: session_count_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/awaiting_elsewhere.sql
pub fn awaiting_elsewhere(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(RemoteRequestRow), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (VALUES (@session)), awaiting AS ( SELECT session, recipient, id, created_at FROM ( SELECT o.sender AS session, o.recipient, o.peer, o.id, o.created_at, o.bounced_at, ROW_NUMBER() OVER ( PARTITION BY o.sender, o.recipient ORDER BY o.created_at DESC, o.id DESC ) AS latest FROM mail_outbox o WHERE o.sender IN (SELECT id FROM selected) AND o.kind = 'request' AND o.direction = 'push' AND substr(o.recipient, 65, 1) = '~' AND o.peer = 'iroh://' || substr(o.recipient, 1, 64) || '/' ) q WHERE latest = 1 AND bounced_at IS NULL AND NOT EXISTS ( SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient = q.session AND m.sender IS NULL AND r.sender = q.recipient AND r.peer = q.peer AND m.created_at >= q.created_at ) ) SELECT a.id, a.recipient AS session, substr(o.body, 1, 512) AS preview, a.created_at, substr(a.recipient, 66) AS name FROM awaiting a JOIN mail_outbox o ON o.id = a.id UNION ALL SELECT o.id, o.recipient, CAST(substr(o.body, 1, 512) AS TEXT) AS preview, o.created_at, COALESCE(f.name, o.recipient) AS name FROM mail_outbox o LEFT JOIN family_remote f ON f.session = o.sender AND f.member = o.recipient WHERE o.sender = @session AND o.direction = 'pull' AND o.kind = 'request' AND o.bounced_at IS NULL AND o.created_at = (SELECT MAX(created_at) FROM mail_outbox WHERE sender = @session AND recipient = o.recipient AND kind = 'request') AND NOT EXISTS (SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient = @session AND r.sender = o.recipient AND m.created_at >= o.created_at)",
    on: db,
    with: [sqlight.text(session)],
    expecting: remote_request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/awaiting_requests.sql
pub fn awaiting_requests(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT recipient AS recipient FROM mail WHERE sender = @session AND kind = 'request' AND delivered_at IS NOT NULL",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/backfill_positions.sql
pub fn backfill_positions(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "WITH positions AS ( SELECT id, ROW_NUMBER() OVER (PARTITION BY recipient ORDER BY created_at, id) AS position FROM mail WHERE delivered_at IS NULL AND dropped_at IS NULL ) UPDATE mail SET position = positions.position FROM positions WHERE mail.id = positions.id",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/bounce_closed.sql
pub fn bounce_closed(
  db db: sqlight.Connection,
  now now: Option(Int),
  recipient recipient: String,
) -> Result(List(BouncedRow), String) {
  albedo_sqlite.rows(
    "UPDATE mail SET dropped_at = @now, payload = NULL, held_until = NULL, last_error = 'recipient closed' WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL AND kind IN ('message', 'task', 'request') RETURNING id, sender, kind, CAST(substr(body, 1, 200) AS TEXT) AS preview",
    on: db,
    with: [sqlight.nullable(sqlight.int, now), sqlight.text(recipient)],
    expecting: bounced_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/closed_label.sql
pub fn closed_label(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(NULLIF(f.name, ''), NULLIF(s.name, ''), s.title) AS label FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id = @session AND (f.closed_at IS NOT NULL OR f.handoff_pending = 1 OR s.peer_closed_at IS NOT NULL) LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/closed_receive.sql
pub fn closed_receive(
  db db: sqlight.Connection,
  recipient recipient: String,
  ids ids: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS closed FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id = @recipient AND (f.closed_at IS NOT NULL OR f.handoff_pending = 1 OR s.peer_closed_at IS NOT NULL) AND EXISTS ( SELECT 1 FROM mail WHERE recipient = @recipient AND kind IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job') AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) )",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(ids)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/create_forwarding.sql
pub fn create_forwarding(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/mail/sql/create_forwarding.sql",
      "CREATE TABLE IF NOT EXISTS mail_outbox (\n id TEXT PRIMARY KEY,\n recipient TEXT NOT NULL,\n sender TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n sender_name TEXT NOT NULL,\n kind TEXT NOT NULL,\n body TEXT NOT NULL,\n created_at INTEGER NOT NULL,\n peer TEXT NOT NULL,\n host TEXT NOT NULL,\n direction TEXT NOT NULL CHECK(direction IN ('push','pull')),\n delivered_at INTEGER,\n bounced_at INTEGER,\n last_error TEXT\n) WITHOUT ROWID;\nCREATE INDEX IF NOT EXISTS mail_outbox_waiting ON mail_outbox(direction,peer,created_at) WHERE delivered_at IS NULL AND bounced_at IS NULL;\nCREATE INDEX IF NOT EXISTS mail_outbox_sender ON mail_outbox(sender,recipient,created_at);\nCREATE TABLE IF NOT EXISTS mail_peers (\n peer TEXT PRIMARY KEY,\n host TEXT NOT NULL,\n unreachable_since INTEGER,\n last_error TEXT,\n collected_at INTEGER\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/mail/sql/create_inbox.sql
pub fn create_inbox(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/mail/sql/create_inbox.sql",
      "CREATE TABLE IF NOT EXISTS mail (\n id TEXT PRIMARY KEY,\n recipient TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n sender TEXT REFERENCES sessions(id) ON DELETE SET NULL,\n sender_name TEXT NOT NULL,\n kind TEXT NOT NULL CHECK(kind IN ('task','request','message','result','unreviewed','webhook','event','chat','continue','acp','shell','note','job')),\n body TEXT NOT NULL,\n created_at INTEGER NOT NULL,\n delivered_at INTEGER,\n delivery_owner TEXT NOT NULL DEFAULT 'mail' CHECK(delivery_owner IN ('mail','input')),\n attempts INTEGER NOT NULL DEFAULT 0,\n last_error TEXT,\n position INTEGER NOT NULL DEFAULT 0,\n display TEXT,\n payload BLOB,\n dropped_at INTEGER,\n deliver TEXT NOT NULL DEFAULT 'steer' CHECK(deliver IN ('steer','wait','alone','next_turn','attach')),\n key TEXT\n);\nCREATE TABLE IF NOT EXISTS mail_stops (\n letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,\n reason TEXT NOT NULL,\n detail TEXT\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/mail/sql/create_remote_mail.sql
pub fn create_remote_mail(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/mail/sql/create_remote_mail.sql",
      "CREATE TABLE IF NOT EXISTS mail_remote (\n letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,\n sender TEXT NOT NULL,\n peer TEXT NOT NULL,\n host TEXT NOT NULL\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/mail/sql/crossed.sql
pub fn crossed(
  db db: sqlight.Connection,
  recipient recipient: String,
  sender sender: String,
) -> Result(List(CrossedRow), String) {
  albedo_sqlite.rows(
    "WITH requests AS ( SELECT id, created_at, delivered_at FROM mail WHERE recipient = @recipient AND sender = @sender AND kind = 'request' AND delivered_at IS NOT NULL UNION ALL SELECT m.id, m.created_at, m.delivered_at FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient = @recipient AND m.sender IS NULL AND r.sender = @sender AND m.kind = 'request' AND m.delivered_at IS NOT NULL AND substr(@sender, 65, 1) = '~' AND r.peer = 'iroh://' || substr(@sender, 1, 64) || '/' ), replies AS ( SELECT id, created_at, delivered_at FROM mail WHERE recipient = @sender AND sender = @recipient AND kind IN ('task', 'request', 'message', 'result') AND dropped_at IS NULL UNION ALL SELECT id, created_at, delivered_at FROM mail_outbox WHERE recipient = @sender AND sender = @recipient AND kind IN ('task', 'request', 'message', 'result') AND bounced_at IS NULL AND direction = 'push' AND substr(@sender, 65, 1) = '~' AND peer = 'iroh://' || substr(@sender, 1, 64) || '/' ), request AS ( SELECT * FROM requests ORDER BY delivered_at DESC, created_at DESC, id DESC LIMIT 1 ), reply AS ( SELECT * FROM replies ORDER BY created_at DESC, id DESC LIMIT 1 ) SELECT request.created_at AS req_created, request.delivered_at AS req_delivered, reply.created_at AS reply_created, reply.delivered_at AS reply_delivered FROM (SELECT 1) LEFT JOIN request ON TRUE LEFT JOIN reply ON TRUE",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(sender)],
    expecting: crossed_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/defer_events.sql
pub fn defer_events(
  db db: sqlight.Connection,
  until until: Int,
  cap cap: Int,
  recipient recipient: String,
  group group: String,
  typing typing: String,
  now now: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mail INDEXED BY mail_waiting SET held_until = min(@until, created_at + @cap) WHERE recipient = @recipient AND key = @group AND kind = 'event' AND delivered_at IS NULL AND dropped_at IS NULL AND (held_until IS NULL OR held_until != min(@until, created_at + @cap)) AND (@typing = 'no' OR (held_until > @now AND held_until < min(@until, created_at + @cap))) RETURNING id AS id",
    on: db,
    with: [
      sqlight.int(until),
      sqlight.int(cap),
      sqlight.text(recipient),
      sqlight.text(group),
      sqlight.text(typing),
      sqlight.int(now),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/delivered_recipients.sql
pub fn delivered_recipients(
  db db: sqlight.Connection,
  sender sender: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT recipient FROM mail WHERE sender=@sender AND kind IN ('task','request') AND delivered_at IS NOT NULL",
    on: db,
    with: [sqlight.text(sender)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/drop.sql
pub fn drop(
  db db: sqlight.Connection,
  now now: Option(Int),
  id id: String,
  recipient recipient: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mail SET dropped_at = @now, payload = NULL, held_until = NULL WHERE id = @id AND recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL RETURNING id AS id",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, now),
      sqlight.text(id),
      sqlight.text(recipient),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/drop_replaced.sql
pub fn drop_replaced(
  db db: sqlight.Connection,
  now now: Option(Int),
  recipient recipient: String,
  key key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET dropped_at = @now, payload = NULL WHERE recipient = @recipient AND key = @key AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, now),
      sqlight.text(recipient),
      sqlight.text(key),
    ],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/exists.sql
pub fn exists(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM mail WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/filed_delivered.sql
pub fn filed_delivered(
  db db: sqlight.Connection,
  key key: String,
  after after: String,
  limit limit: Int,
) -> Result(List(StatusRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, created_at, delivered_at, dropped_at, attempts AS attempts, last_error FROM mail WHERE key = @key AND key IS NOT NULL AND delivered_at IS NOT NULL AND id > @after ORDER BY id LIMIT @limit",
    on: db,
    with: [sqlight.text(key), sqlight.text(after), sqlight.int(limit)],
    expecting: status_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/filed_pending.sql
pub fn filed_pending(
  db db: sqlight.Connection,
  key key: String,
  after after: String,
  limit limit: Int,
) -> Result(List(StatusRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, created_at, delivered_at, dropped_at, attempts AS attempts, last_error FROM mail WHERE key = @key AND key IS NOT NULL AND delivered_at IS NULL AND id > @after ORDER BY id LIMIT @limit",
    on: db,
    with: [sqlight.text(key), sqlight.text(after), sqlight.int(limit)],
    expecting: status_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/forwarding.sql
pub type ForwardingRow {
  ForwardingRow(
    host: String,
    direction: String,
    unreachable_since: Option(Int),
    collected_at: Option(Int),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/forwarding.sql
pub fn forwarding(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(ForwardingRow), String) {
  albedo_sqlite.rows(
    "SELECT o.host, o.direction, p.unreachable_since AS unreachable_since, p.collected_at AS collected_at FROM mail_outbox o LEFT JOIN mail_peers p ON p.peer = o.peer WHERE o.id = @id AND o.delivered_at IS NULL AND o.bounced_at IS NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use host <- decode.field(0, decode.string)
      use direction <- decode.field(1, decode.string)
      use unreachable_since <- decode.field(2, decode.optional(decode.int))
      use collected_at <- decode.field(3, decode.optional(decode.int))
      decode.success(ForwardingRow(
        host:,
        direction:,
        unreachable_since:,
        collected_at:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/group_recipients.sql
pub fn group_recipients(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT recipient FROM mail WHERE key IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/history.sql
pub type HistoryRow {
  HistoryRow(
    id: String,
    recipient: String,
    sender: Option(String),
    sender_name: String,
    kind: String,
    body: String,
    created_at: Int,
    failure: Option(String),
    detail: Option(String),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/history.sql
pub fn history(
  db db: sqlight.Connection,
  recipient recipient: String,
  ids ids: String,
) -> Result(List(HistoryRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, COALESCE(sender, (SELECT r.sender FROM mail_remote r WHERE r.letter = mail.id)) AS sender, sender_name, kind, body, created_at AS created_at, (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure, (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail FROM mail WHERE recipient = @recipient AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use recipient <- decode.field(1, decode.string)
      use sender <- decode.field(2, decode.optional(decode.string))
      use sender_name <- decode.field(3, decode.string)
      use kind <- decode.field(4, decode.string)
      use body <- decode.field(5, decode.string)
      use created_at <- decode.field(6, decode.int)
      use failure <- decode.field(7, decode.optional(decode.string))
      use detail <- decode.field(8, decode.optional(decode.string))
      decode.success(HistoryRow(
        id:,
        recipient:,
        sender:,
        sender_name:,
        kind:,
        body:,
        created_at:,
        failure:,
        detail:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/hold.sql
pub fn hold(
  db db: sqlight.Connection,
  until until: Option(Int),
  id id: String,
  recipient recipient: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET held_until = @until WHERE id = @id AND recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, until),
      sqlight.text(id),
      sqlight.text(recipient),
    ],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/insert_stop.sql
pub fn insert_stop(
  db db: sqlight.Connection,
  letter letter: String,
  reason reason: String,
  detail detail: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO mail_stops(letter,reason,detail) VALUES (@letter,@reason,@detail)",
    on: db,
    with: [
      sqlight.text(letter),
      sqlight.text(reason),
      sqlight.nullable(sqlight.text, detail),
    ],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/insert_waiting.sql
pub fn insert_waiting(
  db db: sqlight.Connection,
  id id: String,
  recipient recipient: String,
  sender sender: Option(String),
  sender_name sender_name: String,
  kind kind: String,
  body body: String,
  created_at created_at: Int,
  at_front at_front: Int,
  display display: Option(String),
  payload payload: Option(BitArray),
  deliver deliver: String,
  delivery_key delivery_key: Option(String),
  capacity capacity: Int,
) -> Result(List(String), sqlight.Error) {
  albedo_sqlite.rows_native(
    "INSERT INTO mail(id, recipient, sender, sender_name, kind, body, created_at, position, display, payload, deliver, key) SELECT @id, @recipient, @sender, @sender_name, @kind, @body, @created_at, CASE WHEN @at_front = 1 THEN COALESCE((SELECT MIN(position) FROM mail WHERE recipient=@recipient AND delivered_at IS NULL AND dropped_at IS NULL ), 1) - 1 ELSE COALESCE((SELECT MAX(position) FROM mail WHERE recipient=@recipient AND delivered_at IS NULL AND dropped_at IS NULL ), 0) + 1 END, @display, @payload, @deliver, @delivery_key WHERE (SELECT count(*) FROM mail WHERE recipient=@recipient AND delivered_at IS NULL AND dropped_at IS NULL ) < @capacity RETURNING id AS id",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(recipient),
      sqlight.nullable(sqlight.text, sender),
      sqlight.text(sender_name),
      sqlight.text(kind),
      sqlight.text(body),
      sqlight.int(created_at),
      sqlight.int(at_front),
      sqlight.nullable(sqlight.text, display),
      sqlight.nullable(sqlight.blob, payload),
      sqlight.text(deliver),
      sqlight.nullable(sqlight.text, delivery_key),
      sqlight.int(capacity),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/install_indexes.sql
pub fn install_indexes(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/mail/sql/install_indexes.sql",
      "DROP INDEX IF EXISTS mail_pending;\nCREATE INDEX IF NOT EXISTS mail_waiting ON mail(recipient,position) WHERE\ndelivered_at IS NULL AND dropped_at IS NULL\n;\nCREATE INDEX IF NOT EXISTS mail_conversation ON mail(recipient,sender,created_at);\nCREATE INDEX IF NOT EXISTS mail_outgoing ON mail(sender,recipient,created_at);\nCREATE INDEX IF NOT EXISTS mail_key ON mail(recipient,key) WHERE key IS NOT NULL;\nCREATE INDEX IF NOT EXISTS mail_key_undelivered ON mail(key,id) WHERE key IS NOT NULL AND delivered_at IS NULL;\nCREATE INDEX IF NOT EXISTS mail_key_delivered ON mail(key,id) WHERE key IS NOT NULL AND delivered_at IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/mail/sql/is_child_of.sql
pub fn is_child_of(
  db db: sqlight.Connection,
  session session: String,
  parent parent: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS is_child FROM session_family WHERE session = @session AND parent = @parent LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.text(parent)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/latest_request.sql
pub type LatestRequestRow {
  LatestRequestRow(id: String, preview: String, created_at: Int)
}

/// Generated from src/albedo/records/storage/mail/sql/latest_request.sql
pub fn latest_request(
  db db: sqlight.Connection,
  recipient recipient: String,
  sender sender: String,
) -> Result(List(LatestRequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, CAST(substr(body, 1, 512) AS TEXT) AS preview, created_at FROM mail WHERE recipient = @recipient AND sender = @sender AND kind = 'request' AND delivered_at IS NOT NULL ORDER BY created_at DESC, id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(sender)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use preview <- decode.field(1, decode.string)
      use created_at <- decode.field(2, decode.int)
      decode.success(LatestRequestRow(id:, preview:, created_at:))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/owed_counts.sql
pub fn owed_counts(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(SessionCountRow), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (SELECT value FROM json_each(CAST(@ids AS TEXT))), local AS ( SELECT p.session, p.sender FROM ( SELECT m.recipient AS session, m.sender, MAX(m.delivered_at) AS asked FROM mail m WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NOT NULL AND m.delivered_at IS NOT NULL AND m.kind IN ('task', 'request') GROUP BY m.recipient, m.sender ) p WHERE NOT EXISTS ( SELECT 1 FROM mail r WHERE r.recipient = p.sender AND r.sender = p.session AND r.created_at >= p.asked ) ), mesh AS ( SELECT session, sender, id, delivered_at FROM ( SELECT m.recipient AS session, r.sender, r.peer, m.id, m.delivered_at, ROW_NUMBER() OVER ( PARTITION BY m.recipient, r.sender ORDER BY m.delivered_at DESC, m.created_at DESC, m.id DESC ) AS latest FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NULL AND m.kind = 'request' AND m.delivered_at IS NOT NULL AND substr(r.sender, 65, 1) = '~' AND r.peer = 'iroh://' || substr(r.sender, 1, 64) || '/' ) q WHERE latest = 1 AND NOT EXISTS ( SELECT 1 FROM mail_outbox o WHERE o.sender = q.session AND o.recipient = q.sender AND o.created_at >= q.delivered_at AND o.direction = 'push' AND o.peer = q.peer ) ) SELECT session AS session, CAST(COUNT(*) AS INTEGER) AS count FROM (SELECT session FROM local UNION ALL SELECT session FROM mesh) GROUP BY session",
    on: db,
    with: [sqlight.text(ids)],
    expecting: session_count_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/owed_elsewhere.sql
pub fn owed_elsewhere(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(RemoteRequestRow), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (VALUES (@session)), owed AS ( SELECT session, sender, id, delivered_at FROM ( SELECT m.recipient AS session, r.sender, r.peer, m.id, m.delivered_at, ROW_NUMBER() OVER ( PARTITION BY m.recipient, r.sender ORDER BY m.delivered_at DESC, m.created_at DESC, m.id DESC ) AS latest FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NULL AND m.kind = 'request' AND m.delivered_at IS NOT NULL AND substr(r.sender, 65, 1) = '~' AND r.peer = 'iroh://' || substr(r.sender, 1, 64) || '/' ) q WHERE latest = 1 AND NOT EXISTS ( SELECT 1 FROM mail_outbox o WHERE o.sender = q.session AND o.recipient = q.sender AND o.created_at >= q.delivered_at AND o.direction = 'push' AND o.peer = q.peer ) ) SELECT o.id, o.sender AS session, substr(m.body, 1, 512) AS preview, m.created_at, m.sender_name AS name FROM owed o JOIN mail m ON m.id = o.id",
    on: db,
    with: [sqlight.text(session)],
    expecting: remote_request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/owed_requests.sql
pub fn owed_requests(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT sender AS sender FROM mail WHERE recipient = @session AND sender IS NOT NULL AND kind = 'request' AND delivered_at IS NOT NULL",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/owed_senders.sql
pub fn owed_senders(
  db db: sqlight.Connection,
  recipient recipient: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (VALUES (@recipient)), local AS ( SELECT p.session, p.sender FROM ( SELECT m.recipient AS session, m.sender, MAX(m.delivered_at) AS asked FROM mail m WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NOT NULL AND m.delivered_at IS NOT NULL AND m.kind IN ('task', 'request') GROUP BY m.recipient, m.sender ) p WHERE NOT EXISTS ( SELECT 1 FROM mail r WHERE r.recipient = p.sender AND r.sender = p.session AND r.created_at >= p.asked ) ), mesh AS ( SELECT session, sender, id, delivered_at FROM ( SELECT m.recipient AS session, r.sender, r.peer, m.id, m.delivered_at, ROW_NUMBER() OVER ( PARTITION BY m.recipient, r.sender ORDER BY m.delivered_at DESC, m.created_at DESC, m.id DESC ) AS latest FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NULL AND m.kind = 'request' AND m.delivered_at IS NOT NULL AND substr(r.sender, 65, 1) = '~' AND r.peer = 'iroh://' || substr(r.sender, 1, 64) || '/' ) q WHERE latest = 1 AND NOT EXISTS ( SELECT 1 FROM mail_outbox o WHERE o.sender = q.session AND o.recipient = q.sender AND o.created_at >= q.delivered_at AND o.direction = 'push' AND o.peer = q.peer ) ) SELECT sender FROM local UNION ALL SELECT sender FROM mesh",
    on: db,
    with: [sqlight.text(recipient)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/parent.sql
pub fn parent(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT parent FROM session_family WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/parent_request.sql
pub type ParentRequestRow {
  ParentRequestRow(id: String, preview: String)
}

/// Generated from src/albedo/records/storage/mail/sql/parent_request.sql
pub fn parent_request(
  db db: sqlight.Connection,
  recipient recipient: String,
  parent parent: String,
) -> Result(List(ParentRequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, CAST(substr(body, 1, 512) AS TEXT) AS preview FROM mail WHERE recipient = @recipient AND sender = @parent AND kind IN ('task', 'request', 'message') AND delivered_at IS NOT NULL ORDER BY created_at DESC, id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(parent)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use preview <- decode.field(1, decode.string)
      decode.success(ParentRequestRow(id:, preview:))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/queue_index.sql
pub type QueueIndexRow {
  QueueIndexRow(
    id: String,
    kind: String,
    deliver: String,
    created_at: Int,
    event_until: Option(Int),
    bytes: Int,
    failure: Option(String),
    detail: Option(String),
    sender_name: String,
  )
}

/// Generated from src/albedo/records/storage/mail/sql/queue_index.sql
pub fn queue_index(
  db db: sqlight.Connection,
  recipient recipient: String,
  ids ids: String,
  include_letters include_letters: String,
) -> Result(List(QueueIndexRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, kind, deliver, created_at, CAST(CASE WHEN kind = 'event' THEN held_until END AS INTEGER) AS event_until, CAST(COALESCE(length(payload), length(CAST(body AS BLOB))) AS INTEGER) AS bytes, (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure, (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail, sender_name FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL AND id NOT IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) AND (@include_letters = 'yes' OR kind NOT IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job')) ORDER BY position, created_at, id",
    on: db,
    with: [
      sqlight.text(recipient),
      sqlight.text(ids),
      sqlight.text(include_letters),
    ],
    expecting: {
      use id <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      use deliver <- decode.field(2, decode.string)
      use created_at <- decode.field(3, decode.int)
      use event_until <- decode.field(4, decode.optional(decode.int))
      use bytes <- decode.field(5, decode.int)
      use failure <- decode.field(6, decode.optional(decode.string))
      use detail <- decode.field(7, decode.optional(decode.string))
      use sender_name <- decode.field(8, decode.string)
      decode.success(QueueIndexRow(
        id:,
        kind:,
        deliver:,
        created_at:,
        event_until:,
        bytes:,
        failure:,
        detail:,
        sender_name:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/queue_page.sql
pub fn queue_page(
  db db: sqlight.Connection,
  recipient recipient: String,
  limit limit: Int,
) -> Result(List(WaitingRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, COALESCE(sender, (SELECT r.sender FROM mail_remote r WHERE r.letter = mail.id)) AS sender, sender_name, kind, body, created_at AS created_at, (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure, (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail, display, payload, deliver, position, attempts, last_error FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL ORDER BY position, created_at, id LIMIT @limit",
    on: db,
    with: [sqlight.text(recipient), sqlight.int(limit)],
    expecting: waiting_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/queue_selected.sql
pub fn queue_selected(
  db db: sqlight.Connection,
  recipient recipient: String,
  ids ids: String,
) -> Result(List(WaitingRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, COALESCE(sender, (SELECT r.sender FROM mail_remote r WHERE r.letter = mail.id)) AS sender, sender_name, kind, body, created_at AS created_at, (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure, (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail, display, payload, deliver, position, attempts, last_error FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) ORDER BY position, created_at, id",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(ids)],
    expecting: waiting_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/queued_statuses.sql
pub fn queued_statuses(
  db db: sqlight.Connection,
  recipients recipients: String,
) -> Result(List(StatusRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, created_at, delivered_at, dropped_at, attempts AS attempts, last_error FROM mail WHERE recipient IN (SELECT value FROM json_each(CAST(@recipients AS TEXT))) AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.text(recipients)],
    expecting: status_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/receive.sql
pub fn receive(
  db db: sqlight.Connection,
  now now: Option(Int),
  id id: String,
  recipient recipient: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE mail SET delivered_at = @now, payload = NULL, held_until = NULL WHERE id = @id AND recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL RETURNING CAST(created_at AS INTEGER) AS created_at",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, now),
      sqlight.text(id),
      sqlight.text(recipient),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/recipients.sql
pub fn recipients(
  db db: sqlight.Connection,
) -> Result(List(DispatchRow), String) {
  albedo_sqlite.rows(
    "SELECT recipient AS recipient, CAST(COUNT(*) AS INTEGER) AS count, CAST(CASE WHEN typeof(MIN(created_at)) = 'integer' THEN MIN(created_at) ELSE 0 END AS INTEGER) AS oldest FROM mail WHERE delivered_at IS NULL AND dropped_at IS NULL AND deliver IN ('steer', 'wait', 'alone') AND recipient NOT IN (SELECT id FROM sessions WHERE stage = 'importing') AND NOT (kind IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job') AND ( EXISTS ( SELECT 1 FROM session_family WHERE session_family.session = mail.recipient AND session_family.closed_at IS NOT NULL ) OR EXISTS ( SELECT 1 FROM sessions WHERE sessions.id = mail.recipient AND sessions.peer_closed_at IS NOT NULL ) )) GROUP BY recipient ORDER BY MIN(created_at)",
    on: db,
    with: [],
    expecting: dispatch_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/record_failure.sql
pub fn record_failure(
  db db: sqlight.Connection,
  reason reason: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET attempts = attempts + 1, last_error = @reason WHERE id = @id AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.nullable(sqlight.text, reason), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/release_hold.sql
pub fn release_hold(
  db db: sqlight.Connection,
  id id: String,
  recipient recipient: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET held_until = NULL WHERE id = @id AND recipient = @recipient",
    on: db,
    with: [sqlight.text(id), sqlight.text(recipient)],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/replace.sql
pub fn replace(
  db db: sqlight.Connection,
  body body: String,
  display display: Option(String),
  payload payload: Option(BitArray),
  id id: String,
  recipient recipient: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mail SET body = @body, display = @display, payload = @payload, held_until = NULL WHERE id = @id AND recipient = @recipient AND kind = 'chat' AND delivered_at IS NULL AND dropped_at IS NULL RETURNING id AS id",
    on: db,
    with: [
      sqlight.text(body),
      sqlight.nullable(sqlight.text, display),
      sqlight.nullable(sqlight.blob, payload),
      sqlight.text(id),
      sqlight.text(recipient),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/reply_times.sql
pub type ReplyTimesRow {
  ReplyTimesRow(asked: Option(Int), answered: Option(Int))
}

/// Generated from src/albedo/records/storage/mail/sql/reply_times.sql
pub fn reply_times(
  db db: sqlight.Connection,
  parent parent: String,
  child child: String,
) -> Result(List(ReplyTimesRow), String) {
  albedo_sqlite.rows(
    "WITH selected(id) AS (VALUES (@parent), (@child)), owed AS ( SELECT session, sender, id, delivered_at FROM ( SELECT m.recipient AS session, r.sender, r.peer, m.id, m.delivered_at, ROW_NUMBER() OVER ( PARTITION BY m.recipient, r.sender ORDER BY m.delivered_at DESC, m.created_at DESC, m.id DESC ) AS latest FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NULL AND m.kind = 'request' AND m.delivered_at IS NOT NULL AND substr(r.sender, 65, 1) = '~' AND r.peer = 'iroh://' || substr(r.sender, 1, 64) || '/' ) q WHERE latest = 1 AND NOT EXISTS ( SELECT 1 FROM mail_outbox o WHERE o.sender = q.session AND o.recipient = q.sender AND o.created_at >= q.delivered_at AND o.direction = 'push' AND o.peer = q.peer ) ), awaiting AS ( SELECT session, recipient, id, created_at FROM ( SELECT o.sender AS session, o.recipient, o.peer, o.id, o.created_at, o.bounced_at, ROW_NUMBER() OVER ( PARTITION BY o.sender, o.recipient ORDER BY o.created_at DESC, o.id DESC ) AS latest FROM mail_outbox o WHERE o.sender IN (SELECT id FROM selected) AND o.kind = 'request' AND o.direction = 'push' AND substr(o.recipient, 65, 1) = '~' AND o.peer = 'iroh://' || substr(o.recipient, 1, 64) || '/' ) q WHERE latest = 1 AND bounced_at IS NULL AND NOT EXISTS ( SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id WHERE m.recipient = q.session AND m.sender IS NULL AND r.sender = q.recipient AND r.peer = q.peer AND m.created_at >= q.created_at ) ) SELECT CASE WHEN substr(@parent, 65, 1) = '~' THEN (SELECT delivered_at FROM owed WHERE session = @child AND sender = @parent) WHEN substr(@child, 65, 1) = '~' THEN (SELECT created_at FROM awaiting WHERE session = @parent AND recipient = @child) ELSE (SELECT MAX(delivered_at) FROM mail WHERE recipient = @child AND sender = @parent AND kind IN ('task', 'request')) END AS asked, (SELECT MAX(created_at) FROM mail WHERE recipient = @parent AND sender = @child) AS answered",
    on: db,
    with: [sqlight.text(parent), sqlight.text(child)],
    expecting: {
      use asked <- decode.field(0, decode.optional(decode.int))
      use answered <- decode.field(1, decode.optional(decode.int))
      decode.success(ReplyTimesRow(asked:, answered:))
    },
  )
}

/// Generated from src/albedo/records/storage/mail/sql/session_label.sql
pub fn session_label(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(NULLIF(f.name, ''), NULLIF(s.name, ''), s.title) AS label FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id = @session LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/statuses.sql
pub fn statuses(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(StatusRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, recipient AS recipient, created_at, delivered_at, dropped_at, attempts AS attempts, last_error FROM mail WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: status_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/still_waiting.sql
pub fn still_waiting(
  db db: sqlight.Connection,
  recipient recipient: String,
  ids ids: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(recipient), sqlight.text(ids)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/undelivered.sql
pub fn undelivered(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM mail WHERE id = @id AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/update_group_key.sql
pub fn update_group_key(
  db db: sqlight.Connection,
  key key: Option(String),
  ids ids: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET key=@key WHERE key IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.nullable(sqlight.text, key), sqlight.text(ids)],
  )
}

/// Generated from src/albedo/records/storage/mail/sql/upgrade_mail_columns.sql
pub fn upgrade_mail_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/mail/sql/upgrade_mail_columns.sql",
      #("mail", [
        #(
          "delivery_owner",
          "ALTER TABLE mail ADD COLUMN delivery_owner TEXT NOT NULL DEFAULT 'mail' CHECK(delivery_owner IN ('mail','input'));",
        ),
        #(
          "position",
          "ALTER TABLE mail ADD COLUMN position INTEGER NOT NULL DEFAULT 0;",
        ),
        #("display", "ALTER TABLE mail ADD COLUMN display TEXT;"),
        #("payload", "ALTER TABLE mail ADD COLUMN payload BLOB;"),
        #("dropped_at", "ALTER TABLE mail ADD COLUMN dropped_at INTEGER;"),
        #(
          "deliver",
          "ALTER TABLE mail ADD COLUMN deliver TEXT NOT NULL DEFAULT 'steer';",
        ),
        #("key", "ALTER TABLE mail ADD COLUMN key TEXT;"),
        #("held_until", "ALTER TABLE mail ADD COLUMN held_until INTEGER;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/mail/sql/waiting_count.sql
pub fn waiting_count(
  db db: sqlight.Connection,
  recipient recipient: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS count FROM mail WHERE recipient = @recipient AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.text(recipient)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/mail/sql/withdraw.sql
pub fn withdraw(
  db db: sqlight.Connection,
  now now: Option(Int),
  recipient recipient: String,
  key key: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mail SET dropped_at = @now WHERE recipient = @recipient AND (id = @key OR key = @key) AND payload IS NULL AND delivered_at IS NULL AND dropped_at IS NULL RETURNING id AS id",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, now),
      sqlight.text(recipient),
      sqlight.text(key),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

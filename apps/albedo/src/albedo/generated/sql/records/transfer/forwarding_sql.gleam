import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/transfer/forwarding/sql/admit_here.sql
pub type AdmitHereRow {
  AdmitHereRow(
    known: Int,
    stage: Option(String),
    moved: Option(Int),
    local: Int,
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/admit_here.sql
pub fn admit_here(
  db db: sqlight.Connection,
  letter_id letter_id: String,
  recipient recipient: String,
  sender sender: String,
) -> Result(List(AdmitHereRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST((SELECT count(*) FROM mail WHERE id=@letter_id) AS INTEGER) AS known, (SELECT stage FROM sessions WHERE id=@recipient) AS stage, CAST((SELECT moved IS NOT NULL FROM sessions WHERE id=@recipient) AS INTEGER) AS moved, CAST((SELECT count(*) FROM sessions WHERE id=@sender) AS INTEGER) AS local",
    on: db,
    with: [
      sqlight.text(letter_id),
      sqlight.text(recipient),
      sqlight.text(sender),
    ],
    expecting: {
      use known <- decode.field(0, decode.int)
      use stage <- decode.field(1, decode.optional(decode.string))
      use moved <- decode.field(2, decode.optional(decode.int))
      use local <- decode.field(3, decode.int)
      decode.success(AdmitHereRow(known:, stage:, moved:, local:))
    },
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/bounce.sql
pub fn bounce(
  db db: sqlight.Connection,
  bounced_at bounced_at: Option(Int),
  last_error last_error: Option(String),
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mail_outbox SET bounced_at=?,last_error=? WHERE id=? AND bounced_at IS NULL AND delivered_at IS NULL RETURNING host",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, bounced_at),
      sqlight.nullable(sqlight.text, last_error),
      sqlight.text(id),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/collect.sql
pub fn collect(
  db db: sqlight.Connection,
  peer peer: String,
  host host: String,
  collected_at collected_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO mail_peers(peer,host,collected_at) VALUES(?,?,?) ON CONFLICT(peer) DO UPDATE SET host=excluded.host,collected_at=excluded.collected_at",
    on: db,
    with: [
      sqlight.text(peer),
      sqlight.text(host),
      sqlight.nullable(sqlight.int, collected_at),
    ],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/expired_letters.sql
pub type ExpiredLettersRow {
  ExpiredLettersRow(
    id: String,
    recipient: String,
    sender: String,
    sender_name: String,
    kind: String,
    body: String,
    peer: String,
    host: String,
    direction: String,
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/expired_letters.sql
pub fn expired_letters(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
  page_size page_size: Int,
) -> Result(List(ExpiredLettersRow), String) {
  albedo_sqlite.rows(
    "SELECT id, recipient, sender, sender_name, kind, body, peer, host, direction FROM mail_outbox WHERE delivered_at IS NULL AND bounced_at IS NULL AND created_at < @cutoff ORDER BY created_at LIMIT @page_size",
    on: db,
    with: [sqlight.int(cutoff), sqlight.int(page_size)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use recipient <- decode.field(1, decode.string)
      use sender <- decode.field(2, decode.string)
      use sender_name <- decode.field(3, decode.string)
      use kind <- decode.field(4, decode.string)
      use body <- decode.field(5, decode.string)
      use peer <- decode.field(6, decode.string)
      use host <- decode.field(7, decode.string)
      use direction <- decode.field(8, decode.string)
      decode.success(ExpiredLettersRow(
        id:,
        recipient:,
        sender:,
        sender_name:,
        kind:,
        body:,
        peer:,
        host:,
        direction:,
      ))
    },
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/queue.sql
pub fn queue(
  db db: sqlight.Connection,
  id id: String,
  recipient recipient: String,
  sender sender: String,
  sender_name sender_name: String,
  kind kind: String,
  body body: String,
  created_at created_at: Int,
  peer peer: String,
  host host: String,
  direction direction: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO mail_outbox(id,recipient,sender,sender_name,kind,body,created_at,peer,host,direction) VALUES(?,?,?,?,?,?,?,?,?,?)",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(recipient),
      sqlight.text(sender),
      sqlight.text(sender_name),
      sqlight.text(kind),
      sqlight.text(body),
      sqlight.int(created_at),
      sqlight.text(peer),
      sqlight.text(host),
      sqlight.text(direction),
    ],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/reachable.sql
pub fn reachable(
  db db: sqlight.Connection,
  peer peer: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail_peers SET unreachable_since=NULL,last_error=NULL WHERE peer=? AND unreachable_since IS NOT NULL",
    on: db,
    with: [sqlight.text(peer)],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/record_remote_sender.sql
pub fn record_remote_sender(
  db db: sqlight.Connection,
  letter letter: String,
  sender sender: String,
  peer peer: String,
  host host: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO mail_remote(letter,sender,peer,host) VALUES(?,?,?,?)",
    on: db,
    with: [
      sqlight.text(letter),
      sqlight.text(sender),
      sqlight.text(peer),
      sqlight.text(host),
    ],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/settle.sql
pub fn settle(
  db db: sqlight.Connection,
  delivered_at delivered_at: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET delivered_at=? WHERE id=? AND delivered_at IS NULL",
    on: db,
    with: [sqlight.nullable(sqlight.int, delivered_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/settle_acks.sql
pub fn settle_acks(
  db db: sqlight.Connection,
  delivered_at delivered_at: Option(Int),
  id id: String,
  peer peer: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail_outbox SET delivered_at=?,last_error=NULL WHERE id=? AND peer=? AND delivered_at IS NULL",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, delivered_at),
      sqlight.text(id),
      sqlight.text(peer),
    ],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/sweep.sql
pub fn sweep(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT peer FROM mail_outbox WHERE direction='push' AND delivered_at IS NULL AND bounced_at IS NULL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/unreachable.sql
pub fn unreachable(
  db db: sqlight.Connection,
  peer peer: String,
  host host: String,
  unreachable_since unreachable_since: Option(Int),
  last_error last_error: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO mail_peers(peer,host,unreachable_since,last_error) VALUES(?,?,?,?) ON CONFLICT(peer) DO UPDATE SET unreachable_since=COALESCE(mail_peers.unreachable_since,excluded.unreachable_since),last_error=excluded.last_error",
    on: db,
    with: [
      sqlight.text(peer),
      sqlight.text(host),
      sqlight.nullable(sqlight.int, unreachable_since),
      sqlight.nullable(sqlight.text, last_error),
    ],
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/waiting.sql
pub type WaitingRow {
  WaitingRow(
    id: String,
    recipient: String,
    sender: String,
    sender_name: String,
    kind: String,
    body: String,
  )
}

/// Generated from src/albedo/records/transfer/forwarding/sql/waiting.sql
pub fn waiting(
  db db: sqlight.Connection,
  direction direction: String,
  param param: String,
  param_2 param_2: Int,
) -> Result(List(WaitingRow), String) {
  albedo_sqlite.rows(
    "SELECT id,recipient,sender,sender_name,kind,body FROM mail_outbox WHERE direction=? AND peer=? AND delivered_at IS NULL AND bounced_at IS NULL ORDER BY created_at,id LIMIT ?",
    on: db,
    with: [sqlight.text(direction), sqlight.text(param), sqlight.int(param_2)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use recipient <- decode.field(1, decode.string)
      use sender <- decode.field(2, decode.string)
      use sender_name <- decode.field(3, decode.string)
      use kind <- decode.field(4, decode.string)
      use body <- decode.field(5, decode.string)
      decode.success(WaitingRow(
        id:,
        recipient:,
        sender:,
        sender_name:,
        kind:,
        body:,
      ))
    },
  )
}

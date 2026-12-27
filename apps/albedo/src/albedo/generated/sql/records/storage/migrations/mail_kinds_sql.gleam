import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/mail_kinds/sql/move_remote_mail_with_legacy_parent.sql
pub fn move_remote_mail_with_legacy_parent(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/mail_kinds/sql/move_remote_mail_with_legacy_parent.sql",
      "ALTER TABLE mail_remote RENAME TO mail_remote_legacy_parent;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/mail_kinds/sql/restore_legacy_inbox.sql
pub fn restore_legacy_inbox(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/mail_kinds/sql/restore_legacy_inbox.sql",
      "-- albedo: requires table temp.mail_kept\nINSERT INTO mail(\n  id, recipient, sender, sender_name, kind, body, created_at, delivered_at,\n  delivery_owner, attempts, last_error, position, display, payload, dropped_at,\n  deliver, key, held_until\n)\nSELECT id, recipient, sender, sender_name,\n  CASE kind\n    WHEN 'event_tool' THEN 'event'\n    WHEN 'event_turn' THEN 'event'\n    WHEN 'event_next' THEN 'note'\n    ELSE kind\n  END,\n  body, created_at, delivered_at, delivery_owner, attempts, last_error,\n  position, display, payload, dropped_at,\n  CASE kind\n    WHEN 'webhook' THEN 'wait'\n    WHEN 'event_turn' THEN 'wait'\n    WHEN 'acp' THEN 'alone'\n    WHEN 'event_next' THEN 'next_turn'\n    WHEN 'shell' THEN 'attach'\n    ELSE 'steer'\n  END,\n  key, held_until\nFROM temp.mail_kept;\n-- albedo: requires table temp.mail_remote_kept\nINSERT INTO mail_remote(letter, sender, peer, host)\nSELECT letter, sender, peer, host FROM temp.mail_remote_kept;\n-- albedo: requires table temp.mail_stops_kept\nINSERT INTO mail_stops(letter, reason, detail)\nSELECT letter, reason, detail FROM temp.mail_stops_kept;\n-- albedo: requires table temp.mail_kept\nDROP TABLE temp.mail_kept;\n-- albedo: requires table temp.mail_remote_kept\nDROP TABLE temp.mail_remote_kept;\n-- albedo: requires table temp.mail_stops_kept\nDROP TABLE temp.mail_stops_kept;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/mail_kinds/sql/restore_remote_mail_with_current_parent.sql
pub fn restore_remote_mail_with_current_parent(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/mail_kinds/sql/restore_remote_mail_with_current_parent.sql",
      "-- albedo: requires table mail_remote_legacy_parent\nINSERT INTO mail_remote(letter,sender,peer,host)\nSELECT letter,sender,peer,host FROM mail_remote_legacy_parent;\n-- albedo: requires table mail_remote_legacy_parent\nDROP TABLE mail_remote_legacy_parent;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/mail_kinds/sql/stage_legacy_inbox.sql
pub fn stage_legacy_inbox(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/mail_kinds/sql/stage_legacy_inbox.sql",
      "CREATE TEMP TABLE mail_remote_kept AS\nSELECT letter, sender, peer, host FROM mail_remote;\nCREATE TEMP TABLE mail_stops_kept AS\nSELECT letter, reason, detail FROM mail_stops;\nCREATE TEMP TABLE mail_kept AS\nSELECT id, recipient, sender, sender_name, kind, body, created_at, delivered_at,\n  delivery_owner, attempts, last_error, position, display, payload, dropped_at,\n  key, held_until\nFROM mail;\nDROP TABLE mail;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/mail_kinds/sql/table_definition.sql
pub fn table_definition(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT sql AS definition FROM sqlite_master WHERE type = 'table' AND name = 'mail'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

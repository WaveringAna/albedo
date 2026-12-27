//// A mail table created before requests, events, stored inputs, notes or a
//// separate delivery checks its kind against a list without them; SQLite
//// cannot change a CHECK in place, so the table is copied into the current
//// schema once. The caller adds the newer columns first, so the copy keeps
//// them. An event's kind used to say when it was read; the copy splits that
//// into its kind and its delivery.

import albedo/generated/sql/records/storage/mail_sql
import albedo/generated/sql/records/storage/migrations/mail_kinds_sql
import albedo_sdk/store
import albedo_sqlite/generated/sql/schema_sql
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import sqlight

/// Rebuild old mail CHECK constraints while preserving child rows and foreign keys.
pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(repair_remote_parent(db))
  use definition <- result.try(mail_kinds_sql.table_definition(db:))
  let current = case definition {
    [definition] ->
      string.contains(definition, "'request'")
      && string.contains(definition, "'job'")
    _ -> True
  }
  case current {
    True -> Ok(Nil)
    False ->
      store.transaction(db, fn() {
        // Dropping the parent cascades to both child tables. Stage their rows
        // before using the ordinary initializer to recreate the parent.
        use _ <- result.try(mail_kinds_sql.stage_legacy_inbox(db:))
        use _ <- result.try(mail_sql.create_inbox(db:))
        use _ <- result.try(mail_sql.upgrade_mail_columns(db:))
        mail_kinds_sql.restore_legacy_inbox(db:)
      })
  }
}

/// An older rename-and-copy migration left SQLite pointing this child at
/// the retired table. Repair it even when the mail kind list is current.
/// The enclosing inbox initialisation transaction rolls back if a retained
/// letter cannot be attached to its parent.
fn repair_remote_parent(db: sqlight.Connection) -> Result(Nil, String) {
  use keys <- result.try(schema_sql.foreign_keys(db:, name: "mail_remote"))
  let stale =
    list.any(keys, fn(key) {
      key.source == "letter"
      && key.target == Some("id")
      && list.contains(["mail_old_kinds", "mail_before_events"], key.parent)
    })
  case stale {
    False -> Ok(Nil)
    True -> {
      use _ <- result.try(mail_kinds_sql.move_remote_mail_with_legacy_parent(
        db:,
      ))
      use _ <- result.try(mail_sql.create_remote_mail(db:))
      mail_kinds_sql.restore_remote_mail_with_current_parent(db:)
    }
  }
}

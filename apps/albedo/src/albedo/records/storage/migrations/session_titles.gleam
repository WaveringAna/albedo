//// Mark sessions with existing history as having used their initial title attempt.

import albedo/generated/sql/records/storage/migrations/session_titles_sql
import albedo_clock
import albedo_sdk/store
import gleam/result

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use applied <- result.try(session_titles_sql.applied(db:))
      case applied {
        [_, ..] -> Ok(Nil)
        [] -> {
          use _ <- result.try(session_titles_sql.mark_existing(db:))
          session_titles_sql.mark_applied(
            db:,
            applied_at: albedo_clock.system_seconds(),
          )
        }
      }
    })
  })
}

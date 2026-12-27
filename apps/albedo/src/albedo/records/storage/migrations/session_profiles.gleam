//// Which profiles wrote each session's rows, so a profile rename finds every
//// session with rows from it without reading the transcript.

import albedo/generated/sql/records/storage/migrations/session_profiles_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/result

/// Backfills `session_profiles` once, then triggers keep it as rows are
/// written. The backfill reads every row, payloads and all, so it runs in the
/// same transaction that installs the triggers: an interrupted start does it
/// again.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(
        session_profiles_sql.has_trigger(db:)
        |> albedo_sqlite.first(missing: "schema unreadable"),
      )
      case installed {
        0 -> {
          use _ <- result.try(session_profiles_sql.backfill_profiles(db:))
          session_profiles_sql.maintain_session_profiles(db:)
        }
        _ -> Ok(Nil)
      }
    })
  })
}

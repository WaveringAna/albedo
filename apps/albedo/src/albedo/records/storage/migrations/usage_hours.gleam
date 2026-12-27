//// Hourly totals of what the provider calls used, so a usage summary reads a
//// few rows instead of the whole request ledger, and deleting a session does
//// not take its past use out of the totals.

import albedo/generated/sql/records/storage/migrations/usage_hours_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/result

// Imported history is inserted while its session is still importing. It made
// no provider call here, so only calls made after it is active count.

/// Backfills `usage_hours` from the rows that exist, once, then the trigger
/// keeps it as rows are written. The backfill and the trigger go in one
/// transaction, so the totals are never half built: the trigger's presence is
/// the marker, and an interrupted start does it again. A session deleted
/// before this ran has no rows to count, and its use is not in the totals.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(
        usage_hours_sql.has_trigger(db:)
        |> albedo_sqlite.first(missing: "schema unreadable"),
      )
      case installed {
        0 -> {
          use _ <- result.try(usage_hours_sql.backfill_totals(db:))
          usage_hours_sql.maintain_usage_hours(db:)
        }
        _ -> Ok(Nil)
      }
    })
  })
}

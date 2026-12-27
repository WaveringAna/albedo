//// Rename the reasoning effort sessions saved as Antigravity's `extra-low`
//// to `minimal`, the level `types.Effort` names it, once per home. Profiles'
//// saved efforts are renamed with the other profile upgrades in
//// `account_migration`.

import albedo/generated/sql/records/storage/migrations/effort_names_sql
import albedo_clock
import albedo_sdk/store
import gleam/result

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use applied <- result.try(effort_names_sql.applied(db:))
      case applied {
        [_, ..] -> Ok(Nil)
        [] -> {
          use _ <- result.try(effort_names_sql.rename_effort(db:))
          effort_names_sql.mark_applied(
            db:,
            applied_at: albedo_clock.system_seconds(),
          )
        }
      }
    })
  })
}

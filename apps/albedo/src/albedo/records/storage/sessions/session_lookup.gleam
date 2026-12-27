//// A session's stored facts by id, with a missing session as a refusal.

import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/sessions/session_rows
import albedo_sdk/history
import albedo_sdk/session_info.{type Info}
import albedo_sdk/storage
import gleam/option
import gleam/result
import sqlight

/// The session's info, or `SessionNotFound` when it does not exist or is still
/// importing.
pub fn info(ledger: storage.Storage, id: String) -> Result(Info, Refusal) {
  use found <- result.try(history.find(ledger, id) |> refusal.storage)
  option.to_result(found, refusal.SessionNotFound)
}

/// `info` inside a query the caller already holds.
pub fn info_in(db: sqlight.Connection, id: String) -> Result(Info, Refusal) {
  use found <- result.try(session_rows.info(db, id) |> refusal.storage)
  option.to_result(found, refusal.SessionNotFound)
}

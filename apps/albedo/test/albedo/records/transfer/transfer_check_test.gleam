//// What a target's transfer check refuses, and with which code. A source
//// reads `transfer_unsupported` from the check as an older target, so an
//// extension that is built in but failed to load must answer
//// `transfer_extension_unavailable` instead. E2E daemons can't quarantine an
//// extension on demand, so this calls the classifier with real adapters,
//// for owners of tables and owners of files only.

import albedo/records/transfer/transfers.{Entry, File, Refusal, Rows}
import albedo_sdk/transfer
import gleeunit/should

fn adapters() -> List(transfer.Adapter) {
  [
    transfer.declare("core", [transfer.Table("sessions", 1, "1")], []),
  ]
}

fn columns(table: String) -> Result(List(String), transfers.Refusal) {
  case table {
    "sessions" -> Ok(["id", "model"])
    _ -> Ok([])
  }
}

fn segment(
  owner: String,
  name: String,
  version: Int,
  columns: List(String),
) -> transfers.Entry {
  Entry(Rows, transfer.Segment(owner, name, version, columns, 0, 0, ""))
}

fn code(segments: List(transfers.Entry), quarantined: List(String)) -> String {
  case transfers.admits(adapters(), quarantined, columns, segments) {
    Ok(Nil) -> "ok"
    Error(Refusal(code, _)) -> code
  }
}

pub fn a_target_with_every_column_admits_the_rows_test() -> Nil {
  code([segment("core", "sessions", 1, ["id"])], [])
  |> should.equal("ok")
}

pub fn a_column_or_version_the_target_lacks_is_a_version_refusal_test() -> Nil {
  code([segment("core", "sessions", 1, ["id", "pending_switch_model"])], [])
  |> should.equal("transfer_version")
  code([segment("core", "sessions", 2, ["id"])], [])
  |> should.equal("transfer_version")
}

pub fn an_extension_never_built_in_is_unsupported_test() -> Nil {
  code([segment("discord", "discord_bots", 1, ["id"])], [])
  |> should.equal("transfer_unsupported")
  code([segment("core", "session_profiles", 1, ["id"])], [])
  |> should.equal("transfer_unsupported")
}

pub fn an_extension_that_failed_to_load_is_unavailable_not_older_test() -> Nil {
  code([segment("discord", "discord_bots", 1, ["id"])], ["discord"])
  |> should.equal("transfer_extension_unavailable")
}

/// The entry a source sends for an owner that carries only files.
fn files_of(owner: String) -> transfers.Entry {
  Entry(File, transfer.Segment(owner, "notes.md", 0, [], 0, 0, ""))
}

pub fn an_owner_of_files_only_is_checked_like_a_table_owner_test() -> Nil {
  transfers.admits(
    [transfer.declare("memory", [], []), ..adapters()],
    [],
    columns,
    [files_of("memory")],
  )
  |> should.equal(Ok(Nil))
  code([files_of("memory")], [])
  |> should.equal("transfer_unsupported")
  code([files_of("memory")], ["memory"])
  |> should.equal("transfer_extension_unavailable")
}

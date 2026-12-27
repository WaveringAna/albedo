//// Local export for the mesh controller. It closes admission before calling
//// and keeps it closed until the quorum accepts or rejects the checkpoint.
//// Unlike a move this never publishes a destination or a reusable receipt.

import albedo/generated/sql/session/checkpoints_sql
import albedo/platform/mesh/fence
import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/transfer/move_profiles
import albedo/records/transfer/moves
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfer_files
import albedo/records/transfer/transfers.{type Refusal, Refusal}
import albedo/runtime
import albedo/session
import albedo_file
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_wire/transfers as wire
import gleam/bool
import gleam/dict
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import sqlight

/// A generation is required when sealing a reservation for a completed turn.
/// Initial enrollment can checkpoint an idle session without a live actor.
pub fn export(
  id: String,
  transfer_id: String,
  home: String,
  host: runtime.Runtime,
  generation: Option(String),
  acknowledged: Bool,
) -> Result(#(String, String), refusal.Refusal) {
  {
    use _ <- result.try(transfers.valid_id(transfer_id))
    use adapters <- result.try(barrier(host, home, id, generation, acknowledged))
    let ledger = runtime.ledger(host)
    store.snapshot(ledger, fn(db) {
      use workspace <- result.try(ready(db, id, acknowledged))
      let scope = transfer.Scope(home, [id], workspace)
      use activation <- result.try(activation(db, id))
      use origin <- result.try(
        transfer_files.identity(home) |> result.map_error(storage),
      )
      use dir <- staging_directory(home, transfer_id)
      use manifest <- result.try(transfers.export_in(
        db,
        scope,
        adapters,
        transfer_id,
        id,
        origin,
        dir,
      ))
      use _ <- result.try(check_segments(manifest.entries))
      Ok(#(
        transfers.encode_manifest(manifest),
        wire.encode_transfer_activation(activation) |> json.to_string,
      ))
    })
  }
  |> result.map_error(fn(error) { refusal.Transfer(error.code, error.detail) })
}

fn barrier(
  host: runtime.Runtime,
  home: String,
  id: String,
  generation: Option(String),
  acknowledged: Bool,
) -> Result(List(transfer.Adapter), Refusal) {
  use _ <- result.try(transfers.valid_id(id))
  use <- bool.guard(
    !fence.enrolled(home, id),
    Error(unsupported("session has no valid failover marker")),
  )
  use <- bool.guard(
    runtime.quarantined(host) != [],
    Error(unsupported("cannot check bindings while extensions are unavailable")),
  )
  use _ <- result.try(
    session.checkpoint_idle(id, generation, acknowledged)
    |> result.map_error(Refusal("session_busy", _)),
  )
  let ledger = runtime.ledger(host)
  // Drain writes queued before the actor's reply. File copies belong on
  // the snapshot reader, not on the daemon's shared writer.
  store.query(ledger, fn(_) { Nil })
  use calls <- result.try(
    conversation.unanswered_tool_calls(ledger, id)
    |> result.map_error(storage),
  )
  use <- bool.guard(
    calls != [],
    Error(Refusal("session_busy", "session has unanswered tool calls")),
  )
  let adapters = core_transfer.adapters(runtime.installed(host))
  use armed <- result.try(
    moves.armed(ledger, adapters, [id]) |> result.map_error(storage),
  )
  use <- bool.guard(
    armed != [],
    Error(unsupported("session has schedules or external bindings")),
  )
  Ok(adapters)
}

/// Unlike an ordinary move, reviewed work can have an interrupted stage.
/// Export it unchanged. Only a recorded, terminal outcome permits review.
fn ready(
  db: sqlight.Connection,
  id: String,
  acknowledged: Bool,
) -> Result(String, Refusal) {
  use rows <- result.try(
    checkpoints_sql.readiness(
      db:,
      acknowledged: case acknowledged {
        True -> 1
        False -> 0
      },
      session: id,
    )
    |> result.map_error(storage),
  )
  case rows {
    [] -> Error(Refusal("session_not_found", "session not found"))
    [row, ..] -> {
      use <- bool.guard(
        row.reason != "",
        Error(Refusal("session_busy", row.reason)),
      )
      use <- bool.guard(
        !string.starts_with(row.workspace, "/")
          || !albedo_file.is_directory(row.workspace),
        Error(unsupported("checkpoint requires an existing local workspace")),
      )
      Ok(row.workspace)
    }
  }
}

fn activation(
  db: sqlight.Connection,
  id: String,
) -> Result(wire.TransferActivation, Refusal) {
  use wants <- result.try(
    move_profiles.wanted_in(db, [id], []) |> result.map_error(storage),
  )
  case wants {
    [#(session_id, profile, model)] if profile != "" && model != "" ->
      Ok(wire.TransferActivation(
        protocol: transfer.protocol,
        sessions: [
          wire.TransferSessionProfile(
            session_id:,
            profile:,
            model:,
            allow_unfit: Some(True),
          ),
        ],
        profiles: Some(dict.new()),
        family: Some(wire.TransferFamily(origin: "", host: "", stubs: [])),
      ))
    _ -> Error(unsupported("session has no saved profile or model"))
  }
}

/// An owner without move bindings can still carry a live subscription or
/// a hook. Allow only known passive state in an automatic checkpoint.
fn check_segments(entries: List(transfers.Entry)) -> Result(Nil, Refusal) {
  use entry <- list.try_each(entries)
  let segment = entry.segment
  use <- bool.guard(entry.kind == transfers.Rows && segment.rows == 0, Ok(Nil))
  case segment.owner {
    "core"
    | "python"
    | "checklist"
    | "skills"
    | "artifacts"
    | "paperclips"
    | "memory"
    | "lcm-memory"
    | "rolling"
    | "snapcompact-memory"
    | "notes"
    | "work" -> Ok(Nil)
    owner -> Error(unsupported("checkpoint cannot carry " <> owner <> " state"))
  }
}

fn staging_directory(
  home: String,
  id: String,
  write: fn(String) -> Result(a, Refusal),
) -> Result(a, Refusal) {
  let root = home <> "/transfers"
  let parent = root <> "/" <> id
  let dir = parent <> "/checkpoint"
  use _ <- result.try(
    transfer_files.ensure_dir(root) |> result.map_error(storage),
  )
  use _ <- result.try(
    albedo_file.make_directory(parent)
    |> result.map_error(fn(error) {
      case error.reason == atom.create("eexist") {
        True -> Refusal("transfer_conflict", "transfer id already in use")
        False -> storage(albedo_file.describe(error.reason))
      }
    }),
  )
  let outcome =
    transfer_files.ensure_dir(dir)
    |> result.map_error(storage)
    |> result.try(fn(_) { write(dir) })
  case outcome {
    Ok(_) -> outcome
    Error(_) -> {
      let _removed = transfer_files.remove_tree(dir)
      let _empty = albedo_file.delete_directory(parent)
      outcome
    }
  }
}

fn storage(detail: String) -> Refusal {
  Refusal("storage", detail)
}

fn unsupported(detail: String) -> Refusal {
  Refusal("transfer_unsupported", detail)
}

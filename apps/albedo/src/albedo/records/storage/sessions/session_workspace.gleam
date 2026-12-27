//// Durable workspace intent. A family move records destinations before any
//// kernel cleanup; each session acknowledges only the revision it applied.

import albedo/generated/sql/records/storage/sessions/session_workspace_sql
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_configuration
import albedo_sdk/location
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Pending =
  session_workspace_sql.PendingInRow

pub type Request {
  Request(
    session: String,
    expected: session_configuration.Version,
    destination: String,
  )
}

pub type ChangeFailure {
  Destination(location.Failure)
  Native(Refusal)
}

pub type Recorded {
  Recorded(
    move_id: String,
    previous: String,
    destination: String,
    affected_count: Int,
    session_ids: List(String),
    truncated: Bool,
  )
}

pub type Report {
  Report(
    applied_count: Int,
    deferred_count: Int,
    applied_ids: List(String),
    deferred_ids: List(String),
    truncated: Bool,
    superseded_count: Int,
  )
}

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  session_workspace_sql.upgrade_sessions(db:) |> result.replace(Nil)
}

pub fn pending_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(Pending), String) {
  use rows <- result.map(session_workspace_sql.pending_in(db:, id: session))
  list.first(rows) |> option.from_result
}

pub fn record(
  ledger: store.Store,
  request: Request,
) -> Result(Recorded, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(family.open_in(db, request.session))
      use current <- result.try({
        session_configuration.read_in(db, request.session)
        |> refusal.storage
      })
      use _ <- result.try(
        case
          current.revision == request.expected.revision
          && current.family.revision == request.expected.family_revision
        {
          True -> Ok(Nil)
          False -> Error(refusal.ConfigurationChanged)
        },
      )
      let move_id =
        request.session
        <> ":"
        <> int.to_string(current.revision)
        <> ":"
        <> int.to_string(current.family.revision)
      let root = request.session
      let workspace = current.workspace
      use counts <- result.try(
        session_workspace_sql.count_matching(db:, root:, workspace:)
        |> refusal.storage,
      )
      use count <- result.try(
        list.first(counts)
        |> result.replace_error("workspace family not found")
        |> refusal.storage,
      )
      use ids <- result.try(
        session_workspace_sql.list_matching(db:, root:, workspace:)
        |> refusal.storage,
      )
      use _ <- result.try(
        session_workspace_sql.record_matching(
          db:,
          root:,
          workspace:,
          destination: Some(request.destination),
          move_id: Some(move_id),
        )
        |> refusal.storage,
      )
      use _ <- result.try({
        family.changed_in(db, request.session) |> refusal.storage
      })
      Ok(Recorded(
        move_id,
        current.workspace,
        request.destination,
        count,
        ids,
        count > list.length(ids),
      ))
    })
  })
}

/// Counts come from the recorded move, including sessions omitted from its
/// bounded notification list. A later move or deletion is reported separately.
pub fn report(
  ledger: store.Store,
  recorded: Recorded,
) -> Result(Report, String) {
  store.snapshot(ledger, fn(db) {
    use counts <- result.try(
      session_workspace_sql.report(
        db: db,
        cwd: recorded.destination,
        workspace_move_id: recorded.move_id,
      )
      |> result.map(
        list.map(_, fn(row) {
          let matched = row.matched
          let applied = row.applied
          let deferred = row.deferred
          #(matched, applied, deferred)
        }),
      )
      |> albedo_sqlite.first(missing: "workspace report unavailable"),
    )
    use applied_ids <- result.try(session_workspace_sql.applied_member_ids(
      db: db,
      workspace_move_id: recorded.move_id,
      cwd: recorded.destination,
    ))
    use deferred_ids <- result.try(session_workspace_sql.deferred_member_ids(
      db: db,
      workspace_move_id: recorded.move_id,
    ))
    Ok(Report(
      counts.1,
      counts.2,
      applied_ids,
      deferred_ids,
      counts.1 > list.length(applied_ids)
        || counts.2 > list.length(deferred_ids),
      recorded.affected_count - counts.1 - counts.2,
    ))
  })
}

/// Page the recorded membership without loading an entire family or starting
/// parked actors. Applied members retain their marker for the final report.
pub fn pending_members(
  ledger: store.Store,
  move_id: String,
  after_id: Option(String),
  limit: Int,
) -> Result(List(String), String) {
  use <- bool.guard(
    when: limit < 1 || limit > 200,
    return: Error("workspace member page limit must be between 1 and 200"),
  )
  store.reading(ledger, fn(db) {
    case after_id {
      Some(after_id) ->
        session_workspace_sql.pending_after(
          db:,
          move_id:,
          after_id:,
          page_size: limit,
        )
      None ->
        session_workspace_sql.pending_first(db:, move_id:, page_size: limit)
    }
    |> result.map(list.map(_, fn(row) { row.id }))
  })
}

/// Cleanup may have taken time. Superseded intent stays pending, and cannot
/// be cleared by the completion of an older move.
pub fn applied(
  ledger: store.Store,
  session: String,
  pending: Pending,
) -> Result(Bool, String) {
  store.query(ledger, fn(db) {
    use rows <- result.try(session_workspace_sql.applied(
      db: db,
      id: session,
      workspace_revision: pending.revision,
      desired_workspace: pending.desired,
    ))
    Ok(rows != [])
  })
}

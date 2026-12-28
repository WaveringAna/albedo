//// Delete an observed family with bounded results and actual stop outcomes.

import albedo/generated/sql/session/registry/session_deletion_sql
import albedo_bytes/scalars
import albedo_clock
import albedo_sqlite

import albedo/assembly/acp/acp_attachments
import albedo/platform/bus/bus
import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/media_uploads
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/runtime
import albedo/session
import albedo_sdk/accounts as account_pools
import albedo_sdk/store
import albedo_wire_router as router
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Report {
  Report(
    deleted_count: Int,
    remaining_count: Int,
    deleted_ids: List(String),
    remaining: List(#(String, String)),
    truncated: Bool,
  )
}

type Deletion {
  Deletion(
    host: runtime.Runtime,
    home: String,
    claim: family.DeletionClaim,
    deadline: Int,
    on_deleted: fn(String) -> Nil,
  )
}

type Progress {
  Progress(deleted_ids: List(String), failures: Dict(String, String))
}

pub fn execute(
  host: runtime.Runtime,
  home: String,
  request: family.DeletionRequest,
  on_deleted: fn(String) -> Nil,
) -> Result(Report, Refusal) {
  let ledger = runtime.ledger(host)
  let token = mail.new_id()
  let admission = case session.live(request.session) {
    Some(worker) -> session.claim_deletion(worker, request, token)
    None ->
      family.claim_deletion(
        ledger,
        request,
        token,
        albedo_clock.monotonic_ms() + 5000,
      )
  }
  use claim <- result.try(case admission {
    Ok(claim) -> Ok(claim)
    Error(error) -> {
      use _ <- result.try(
        family.release_deletion(
          ledger,
          family.DeletionClaim(token, request.session, 0),
        )
        |> refusal.storage,
      )
      Error(error)
    }
  })
  finish(host, home, claim, on_deleted) |> refusal.storage
}

fn finish(
  host: runtime.Runtime,
  home: String,
  claim: family.DeletionClaim,
  on_deleted: fn(String) -> Nil,
) -> Result(Report, String) {
  let ledger = runtime.ledger(host)
  let deletion =
    Deletion(
      host,
      home,
      claim,
      albedo_clock.monotonic_ms() + 30_000,
      on_deleted,
    )
  let outcome = walk(deletion, None, Progress([], dict.new()))
  let released = family.release_deletion(ledger, claim)
  use report <- result.try(outcome)
  use _ <- result.try(released)
  bus.invalidate(
    [router.path(router.ListSessions)],
    report.deleted_ids,
    report.truncated,
  )
  Ok(report)
}

pub fn discard_unused_acp(
  host: runtime.Runtime,
  home: String,
  on_deleted: fn(String) -> Nil,
) -> Result(Nil, String) {
  let ledger = runtime.ledger(host)
  // Leave time for session/new to acquire its first attachment.
  let cutoff = albedo_clock.system_ms() - albedo_clock.delay_ms(60_000)
  use candidates <- result.try(family.unused_acp_sessions(ledger, cutoff))
  list.try_each(candidates, fn(id) {
    use claim <- result.try(acp_attachments.claim_unused(
      id,
      ledger,
      cutoff,
      mail.new_id(),
    ))
    case claim {
      None -> Ok(Nil)
      Some(claim) -> {
        use report <- result.try(finish(host, home, claim, on_deleted))
        list.each(report.deleted_ids, acp_attachments.forget)
        Ok(Nil)
      }
    }
  })
}

fn walk(
  deletion: Deletion,
  after_member: Option(family.DeletionMember),
  progress: Progress,
) -> Result(Report, String) {
  let ledger = runtime.ledger(deletion.host)
  use members <- result.try(family.deletion_members(
    ledger,
    deletion.claim,
    after_member,
  ))
  case members, albedo_clock.monotonic_ms() >= deletion.deadline {
    [], _ | _, True -> report(ledger, deletion.claim, progress)
    _, False -> {
      let progress =
        list.fold(members, progress, fn(progress, member) {
          delete_member(deletion, progress, member)
        })
      walk(deletion, list.last(members) |> option.from_result, progress)
    }
  }
}

fn delete_member(
  deletion: Deletion,
  progress: Progress,
  member: family.DeletionMember,
) -> Progress {
  let remaining_ms = deletion.deadline - albedo_clock.monotonic_ms()
  let removed = case remaining_ms <= 0 {
    True -> Error("deletion deadline reached")
    False -> remove(deletion, member.id, remaining_ms)
  }
  case removed {
    Ok(_) -> {
      deletion.on_deleted(member.id)
      Progress(
        case list.length(progress.deleted_ids) < 200 {
          True -> [member.id, ..progress.deleted_ids]
          False -> progress.deleted_ids
        },
        progress.failures,
      )
    }
    Error(error) ->
      Progress(..progress, failures: case dict.size(progress.failures) < 200 {
        True ->
          dict.insert(progress.failures, member.id, scalars.take(error, 256))
        False -> progress.failures
      })
  }
}

fn remove(
  deletion: Deletion,
  id: String,
  remaining_ms: Int,
) -> Result(Nil, String) {
  use _ <- result.try(case session.live(id) {
    Some(worker) -> session.close_for_deletion(worker, remaining_ms)
    None -> runtime.delete_session(deletion.host, id)
  })
  use _ <- result.try(conversation.delete_claimed(
    runtime.ledger(deletion.host),
    id,
    deletion.claim,
    runtime.cleaners(deletion.host),
  ))
  session.discard_state(deletion.home, id)
  media_uploads.forget(deletion.home, id)
  account_pools.forget_session(id)
  // A file left behind by a failure here is swept at the next start.
  let _removed =
    shell_commands.remove_session(runtime.ledger(deletion.host), id)
  Ok(Nil)
}

fn report(
  ledger: store.Store,
  claim: family.DeletionClaim,
  progress: Progress,
) -> Result(Report, String) {
  use remaining_count <- result.try(
    store.reading(ledger, fn(db) {
      session_deletion_sql.report(db: db, deletion_id: claim.token)
      |> albedo_sqlite.first(missing: "deletion report unavailable")
    }),
  )
  use remaining <- result.try(family.deletion_members(ledger, claim, None))
  let deleted_count = claim.captured_count - remaining_count
  Ok(Report(
    deleted_count,
    remaining_count,
    list.reverse(progress.deleted_ids),
    list.map(remaining, fn(member) {
      #(
        member.id,
        dict.get(progress.failures, member.id)
          |> result.unwrap("deletion did not finish before its deadline"),
      )
    }),
    deleted_count > list.length(progress.deleted_ids)
      || remaining_count > list.length(remaining),
  ))
}

//// The work of the registry's dispatcher: due schedules and waiting mail. The
//// registry runs one dispatcher at a time, in a process of its own, so nothing
//// here holds the registry up.

import albedo/platform/bus/bus
import albedo/platform/mesh/fence
import albedo/platform/refusal.{type Refusal}
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/transfer/forwarding
import albedo/records/transfer/moves
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfers
import albedo/records/usage/wrapped
import albedo/runtime
import albedo/session
import albedo/session/schedule_metrics
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import albedo_env/log
import albedo_sdk/extension
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/settings
import albedo_sdk/store
import albedo_sdk/transfer
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// Finds a session by id through the registry, starting it if it is not
/// running.
type Lookup =
  fn(String) -> Result(session.Session, Refusal)

/// One dispatch: with `schedules`, the tick's housekeeping and due schedules
/// first, then the inbox.
@internal
pub fn run(host: runtime.Runtime, schedules: Bool, lookup: Lookup) -> Nil {
  case schedules {
    True -> {
      use <- metrics.time(metric.ScheduleDispatch)
      let db = runtime.ledger(host)
      let _pruned_ops = operations.prune(db)
      let _pruned_creation = conversation.prune_creation(db)
      forwarding.sweep(db)
      moves.collect_all(db)
      wrapped.prepare(
        db,
        runtime.stats_contributions(host),
        albedo_clock.system_ms(),
      )
      dispatch_schedules(host, lookup)
      dispatch_mail(host, lookup)
    }
    False -> dispatch_mail(host, lookup)
  }
}

fn dispatch_schedules(host: runtime.Runtime, lookup: Lookup) -> Nil {
  let time = albedo_clock.system_seconds()
  list.each(runtime.schedules(host), fn(due) {
    case due(runtime.ledger(host), time) {
      Error(error) -> {
        metrics.count(metric.ScheduleQueryFailed)
        log.warning("scheduler query failed: " <> error)
      }
      Ok(jobs) ->
        list.each(jobs, fn(job) {
          schedule_metrics.occurrence_age(time, job.next_at)
          dispatch_schedule(host, lookup, job)
        })
    }
  })
}

/// Make sure each session with a waiting row that starts a turn reads it: a
/// session not running is loaded and reads its inbox as it starts, and a
/// running one is reminded, which covers a hand-off that did not land. The
/// rows of a session that moved away are settled here instead.
fn dispatch_mail(host: runtime.Runtime, lookup: Lookup) -> Nil {
  let db = runtime.ledger(host)
  case mail.recipients(db) {
    Error(error) -> log.warning("mail inbox query failed: " <> error)
    Ok(recipients) -> list.each(recipients, dispatch_to(host, lookup, _))
  }
}

fn dispatch_to(
  host: runtime.Runtime,
  lookup: Lookup,
  recipient: String,
) -> Nil {
  let db = runtime.ledger(host)
  let outcome = case moves.moved(db, recipient) {
    Error(error) -> Error(refusal.Unavailable(error))
    Ok(Some(record)) ->
      settle_moved(host, recipient, moves.refusal(record).detail)
      |> refusal.storage
    Ok(None) -> lookup(recipient) |> result.map(fn(_) { mail.tell(recipient) })
  }
  case outcome {
    Ok(_) -> Nil
    // Refused by a closing registry: it goes out after the restart.
    Error(refusal.DaemonShuttingDown) -> Nil
    Error(reason) ->
      log.warning(
        "inbox of " <> recipient <> " not read: " <> refusal.explain(reason),
      )
  }
}

/// A moved session runs nothing here, so the rows that would start a turn are
/// settled: a letter's sender is written back to, or its hook or bot disarmed
/// by its owner, and anything else is dropped with the reason. The rows that
/// never start a turn are the session's to write into its transcript.
fn settle_moved(
  host: runtime.Runtime,
  recipient: String,
  detail: String,
) -> Result(Nil, String) {
  let db = runtime.ledger(host)
  use waiting <- result.try(mail.queued(db, recipient))
  list.try_each(waiting, fn(row) {
    case row.delivery, mail.is_letter(row.letter.kind) {
      mail_value.NextTurn, _ | mail_value.Attach, _ -> Ok(Nil)
      _, True -> {
        moves.refuse_letter(
          db,
          core_transfer.adapters(runtime.installed(host)),
          row.letter,
          detail,
        )
        Ok(Nil)
      }
      _, False -> {
        record(db, row.letter.id, detail)
        store.query(db, mail.drop_in(_, recipient, [row.letter.id]))
        |> result.replace(Nil)
      }
    }
  })
}

fn record(db: store.Store, id: String, reason: String) -> Nil {
  case mail.record_failure(db, id, reason) {
    Ok(_) -> Nil
    Error(error) -> log.warning("mail failure could not be saved: " <> error)
  }
}

fn dispatch_schedule(
  host: runtime.Runtime,
  lookup: Lookup,
  job: extension.Due,
) -> Nil {
  let db = runtime.ledger(host)
  use <- bool.guard(fence.protected(settings.home(), job.session), Nil)
  let id = int.to_string(job.id)
  let skipped = job.kind == "heartbeat" && bus.is_running(job.session)
  case
    transfers.occurred(
      db,
      transfer.kind_name(transfer.schedule),
      id,
      int.to_string(job.next_at),
    ),
    lookup(job.session)
  {
    // The daemon this session moved from ran it after its export.
    True, _ -> advance(db, job, metric.ScheduleTransferred)
    False, Error(_) -> metrics.count(metric.ScheduleLookupFailed)
    // A heartbeat skips a busy session.
    False, Ok(_) if skipped -> advance(db, job, metric.ScheduleHeartbeatSkipped)
    False, Ok(_) ->
      case moves.moved(db, job.session) {
        Ok(Some(_)) -> {
          metrics.count(metric.ScheduleMoved)
          moves.refuse(
            db,
            core_transfer.adapters(runtime.installed(host)),
            transfer.Arrival(transfer.schedule, id, job.session),
          )
        }
        Ok(None) ->
          case store_occurrence(db, job, id) {
            Ok(True) -> {
              metrics.count(metric.SchedulePosted)
              moves.ran_schedule(db, job.session, job.id, job.next_at)
            }
            Ok(False) -> metrics.count(metric.ScheduleStale)
            // A full inbox or a failed write: the next tick tries again.
            Error(error) -> {
              metrics.count(metric.SchedulePostFailed)
              log.warning("schedule occurrence not queued: " <> error)
            }
          }
        Error(error) -> {
          metrics.count(metric.ScheduleMoveCheckFailed)
          log.warning("schedule move check failed: " <> error)
        }
      }
  }
}

/// The occurrence's prompt, posted in the transaction that advances it, so
/// it is queued exactly once; False when another tick already advanced it. It
/// steers a running turn like a typed message.
fn store_occurrence(
  db: store.Store,
  job: extension.Due,
  id: String,
) -> Result(Bool, String) {
  let display = "[scheduled " <> job.kind <> " #" <> id <> "] " <> job.prompt
  let text =
    "[scheduled "
    <> job.kind
    <> " #"
    <> id
    <> " — final text stays in this session's transcript and is not delivered to external channels; call a channel's send API explicitly to notify] "
    <> job.prompt
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use <- bool.guard(
        fence.protected(settings.home(), job.session),
        Ok(False),
      )
      use advanced <- result.try(job.advance(
        connection,
        albedo_clock.system_seconds(),
      ))
      use <- bool.guard(!advanced, Ok(False))
      mail.post_input_in(
        connection,
        input.Input(
          job.session,
          input.Daemon("schedule"),
          mail_value.Input(mail_value.Typed),
          text,
          display,
          mail_value.Steer,
          input.Unkeyed,
        ),
      )
      |> result.map_error(input.refused_text)
    })
  })
}

fn advance(
  db: store.Store,
  job: extension.Due,
  skipped: metric.Counter,
) -> Nil {
  case store.query(db, job.advance(_, albedo_clock.system_seconds())) {
    Ok(True) -> metrics.count(skipped)
    Ok(False) -> metrics.count(metric.ScheduleStale)
    Error(error) -> {
      metrics.count(metric.ScheduleAdvanceFailed)
      log.warning("schedule occurrence could not be advanced: " <> error)
    }
  }
}

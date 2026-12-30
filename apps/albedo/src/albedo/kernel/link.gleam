//// The daemon's half of a detached kernel's durable session layer.
////
//// One row per session names its kernel: where its run directory is, the
//// token an attach presents, the workspace and modules it booted with, the
//// last sequence number the daemon sent it, and the process groups it owns,
//// so a kernel found dead after a restart still has its jobs ended. Frames
//// the daemon sent and the kernel has not acknowledged stay in
//// `kernel_outbox`, so a reattach (or a restarted daemon) resends them.
//// `kernel_calls` remembers every host call the kernel made until the kernel
//// has its reply, so a replayed call never runs twice.
////
//// A row also names the `$ALBEDO_HOME` of the daemon that booted the kernel:
//// a daemon started on a copy of this database must leave those kernels
//// alone, since their sockets, tokens and process groups are still another
//// daemon's.

import albedo/generated/sql/kernel/journal_sql
import albedo/generated/sql/kernel/link_sql
import albedo/kernel/process/supervision
import albedo/kernel/protocol/cell_media
import albedo_bytes/ids
import albedo_bytes/packed
import albedo_bytes/scalars
import albedo_clock
import albedo_env/log as env_log
import albedo_sdk/settings
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Orphaned kernels kept for the idle limit; past this many the oldest are
/// ended at the next sweep.
pub const orphans_kept = 64

/// The stored kernel identity, including its owned job groups as JSON.
pub type Record =
  link_sql.KernelRow

/// A fresh kernel identity before its first ledger write.
pub fn fresh(
  session: String,
  cwd: String,
  modules: String,
  runs: String,
) -> Record {
  let kernel = scalars.take(ids.random_hex(16), 16)
  link_sql.KernelRow(
    session:,
    kernel:,
    token: ids.random_hex(16),
    run_dir: runs <> "/" <> kernel,
    cwd:,
    modules:,
    out_seq: 0,
    owned: "{}",
  )
}

/// What the ledger knows about a host call id the kernel sent.
pub type CallState {
  /// Never seen: run it.
  Fresh
  /// Answered already; the reply is still in the outbox.
  Answered
  /// Answered already, but the outbox dropped the reply past its limits
  /// while the kernel was detached: the call ran and nothing will answer it.
  Dropped
  /// Started by an earlier daemon that never answered: effects unknown.
  Unknown
  /// The ledger could not record or read the call claim: do not run it.
  Unavailable
}

/// The callbacks the erlang port owner persists through, bound to one kernel.
pub type Link {
  Link(
    /// Saves a frame before it is sent, and drops what the kernel has
    /// acknowledged up to the given seq (0 for nothing) in the same commit;
    /// an execute frame for a model's cell also saves the cell (id, source)
    /// there, so a cell is never saved without the frame that runs it.
    persist: fn(Int, String, Int, Option(#(String, String))) ->
      Result(Nil, String),
    ack: fn(Int) -> Nil,
    /// Records that a frame with this seq went out unsaved, so a restarted
    /// daemon numbers its next frame past it. The kernel drops a frame whose
    /// seq it has already seen.
    number: fn(Int) -> Result(Nil, String),
    /// Moves every frame numbered `from` or later up by `by`, keeping their
    /// order, when the kernel turns out to have seen those numbers already.
    renumber: fn(Int, Int) -> Result(Nil, String),
    pending: fn() -> Result(List(#(Int, String)), String),
    call: fn(String) -> CallState,
    reply: fn(String, Int, String, Int) -> Result(Nil, String),
    read_media: fn(String, String) -> Result(BitArray, String),
    record: fn(Dynamic) -> Nil,
    forget: fn() -> Result(Nil, String),
    own: fn(String) -> Nil,
    orphan: fn() -> Result(Nil, String),
    lose: fn(Option(String)) -> Nil,
  )
}

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(link_sql.create_link_tables(db: db))
  use _ <- result.try(link_sql.upgrade_kernel_links(db:))
  use _ <- result.try(link_sql.create_stages(db: db))
  use _ <- result.try(link_sql.add_kernel_stages_home(db: db))
  use _ <- result.try(link_sql.install_kernel_records(db: db))
  Ok(Nil)
}

fn ensure(db: sqlight.Connection) -> Result(Nil, String) {
  use present <- result.try(link_sql.ensure(db: db))
  case present {
    [_] -> Ok(Nil)
    _ -> apply(db)
  }
}

/// Record a kernel about to boot, replacing whatever the session had.
pub fn create(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      // A store the runtime did not prepare may not have these tables yet.
      use _ <- result.try(ensure(db))
      use _ <- result.try(orphan_replaced(db, record.session))
      use _ <- result.try(forget_session(db, record.session))
      link_sql.create_link(
        db:,
        session: Some(record.session),
        kernel: record.kernel,
        token: record.token,
        run_dir: record.run_dir,
        cwd: record.cwd,
        modules: record.modules,
        home: Some(settings.home()),
      )
    })
  })
}

/// A staged replacement owns its durable identities without replacing the live link.
pub fn stage(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(ensure(db))
      link_sql.create_stage(
        db:,
        session: Some(record.session),
        kernel: record.kernel,
        token: record.token,
        run_dir: record.run_dir,
        cwd: record.cwd,
        modules: record.modules,
        home: Some(settings.home()),
      )
    })
  })
}

pub fn ready(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.writing(storage, link_sql.ready(
    db: _,
    session: record.session,
    kernel: record.kernel,
  ))
}

/// The previous namespace must have confirmed shutdown before publication.
pub fn publish(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(link_sql.publish(
        db: db,
        session: record.session,
        kernel: record.kernel,
      ))
      use published <- result.try(
        link_sql.published_kernel(db: db, session: record.session)
        |> albedo_sqlite.first(missing: "replacement was not published"),
      )
      use _ <- result.try(case published == record.kernel {
        True -> Ok(Nil)
        False -> Error("another kernel is still published")
      })
      link_sql.delete_published_stage(
        db: db,
        session: record.session,
        kernel: record.kernel,
      )
    })
  })
}

pub fn stages(storage: store.Store) -> Result(List(Record), String) {
  store.reading(storage, link_sql.stages)
}

/// The staged replacement for one session, if present.
pub fn staged(
  storage: store.Store,
  session: String,
) -> Result(Option(Record), String) {
  store.reading(storage, link_sql.staged(db: _, session:))
  |> albedo_sqlite.optional_first
}

/// Boot can use a store that has never initialized the staging table.
pub fn staged_if_available(
  storage: store.Store,
  session: String,
) -> Result(Option(Record), String) {
  store.reading(storage, fn(db) {
    use tables <- result.try(link_sql.stage_table(db:))
    case tables {
      [] -> Ok(None)
      _ -> link_sql.staged(db:, session:) |> albedo_sqlite.optional_first
    }
  })
}

/// A strict observation for destructive lifecycle decisions.
pub fn lookup(
  storage: store.Store,
  session: String,
) -> Result(Option(Record), String) {
  use rows <- result.try(
    store.reading(storage, link_sql.lookup(db: _, session:)),
  )
  Ok(list.first(rows) |> option.from_result)
}

/// The kernel a session last booted, if one is recorded.
pub fn find(storage: store.Store, session: String) -> Option(Record) {
  lookup(storage, session) |> result.unwrap(None)
}

/// The jobs the record's kernel last reported, as `#(id, command)` by id. A
/// service job, which nothing waits on, is left out.
fn owned_jobs(encoded: String) -> List(#(String, String)) {
  let job = {
    use command <- decode.optional_field(
      "command",
      None,
      decode.optional(decode.string),
    )
    use service <- decode.optional_field(
      "service",
      None,
      decode.optional(decode.bool),
    )
    decode.success(#(option.unwrap(command, ""), service == Some(True)))
  }
  let groups = decode.at(["groups"], decode.dict(decode.string, job))
  case json.parse(encoded, groups) {
    Ok(groups) ->
      dict.to_list(groups)
      |> list.filter_map(fn(entry) {
        case entry.1 {
          #(command, False) -> Ok(#(entry.0, command))
          #(_, True) -> Error(Nil)
        }
      })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    Error(_) -> []
  }
}

/// Keep what a kernel found gone was running, so the session's next kernel can
/// name it: the record is about to go, and a starting daemon finds kernels
/// dead before their sessions ask. `forget_session` clears it once that
/// kernel has booted.
pub fn lose(storage: store.Store, record: Record) -> Nil {
  lose_with_reason(storage, record, None)
}

pub fn lose_with_reason(
  storage: store.Store,
  record: Record,
  reason: Option(String),
) -> Nil {
  let jobs = owned_jobs(record.owned)
  case jobs, reason {
    [], None -> Nil
    _, _ -> {
      let jobs_json =
        json.array(jobs, fn(job) {
          json.object([
            #("id", json.string(job.0)),
            #("command", json.string(job.1)),
          ])
        })
      let encoded =
        case reason {
          None -> jobs_json
          Some(why) ->
            json.object([
              #("jobs", jobs_json),
              #("reason", json.string(why)),
            ])
        }
        |> json.to_string
      let _recorded =
        store.query(storage, fn(db) {
          use _ <- result.try(ensure(db))
          link_sql.lose_with_reason(
            db: db,
            session: Some(record.session),
            jobs: encoded,
          )
        })
      Nil
    }
  }
}

pub fn lost_with_reason(
  storage: store.Store,
  session: String,
) -> #(List(#(String, String)), Option(String)) {
  let job = {
    use id <- decode.field("id", decode.string)
    use command <- decode.field("command", decode.string)
    decode.success(#(id, command))
  }
  let entry =
    decode.one_of(decode.map(decode.list(job), fn(jobs) { #(jobs, None) }), [
      {
        use jobs <- decode.optional_field("jobs", [], decode.list(job))
        use reason <- decode.optional_field(
          "reason",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(jobs, reason))
      },
    ])
  store.reading(storage, fn(connection) {
    link_sql.lost_with_reason(db: connection, session: session)
  })
  |> result.unwrap([])
  |> list.first
  |> result.try(fn(encoded) {
    json.parse(encoded, entry) |> result.replace_error(Nil)
  })
  |> result.unwrap(#([], None))
}

pub fn forget_lost(
  storage: store.Store,
  session: String,
) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    use _ <- result.try(ensure(db))
    link_sql.forget_lost(db: db, session: session)
  })
}

/// Every recorded kernel, oldest first: what a starting daemon reattaches.
pub fn all(storage: store.Store) -> List(Record) {
  store.reading(storage, link_sql.all)
  |> result.unwrap([])
}

/// Forget whatever kernel the session had: its row, its outbox, and its
/// call ledger. Also how a deleted session's rows go.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  let changes = [
    link_sql.delete_live_calls,
    link_sql.delete_session_outbox,
    link_sql.delete_staged_calls,
    link_sql.delete_session_stage,
    link_sql.forget_lost,
    link_sql.announce_orphans,
    link_sql.delete_session_link,
  ]
  list.try_each(changes, fn(change) { change(db, session) })
}

/// Recover live local kernels whose ownership record was lost.
pub fn reconcile(storage: store.Store) -> Result(Nil, String) {
  use known <- result.try(
    store.reading(storage, fn(connection) { link_sql.reconcile(db: connection) }),
  )
  case supervision.discover(settings.home(), known) {
    Error(reason) -> {
      env_log.warning("kernel identity reconciliation: " <> reason)
      Ok(Nil)
    }
    Ok(identities) ->
      identities
      |> list.filter_map(fn(identity) {
        decode.run(identity, {
          use run_dir <- decode.field("run_dir", decode.string)
          use cwd <- decode.field("cwd", decode.string)
          use owned <- decode.field("owned", decode.string)
          decode.success(#(run_dir, cwd, owned))
        })
      })
      |> list.try_each(fn(fields) {
        let #(run_dir, cwd, owned) = fields
        let kernel =
          string.split(run_dir, "/") |> list.last |> result.unwrap("")
        recover(storage, kernel, run_dir, cwd, owned)
      })
  }
}

fn recover(
  storage: store.Store,
  kernel: String,
  run_dir: String,
  cwd: String,
  owned: String,
) -> Result(Nil, String) {
  store.writing(storage, link_sql.recover_orphan(
    db: _,
    kernel:,
    session: "recovered-" <> kernel,
    run_dir:,
    cwd:,
    owned:,
    home: settings.home(),
    orphaned_at: albedo_clock.system_ms(),
  ))
}

/// Forget, without touching them, the kernels another daemon booted: rows
/// naming another home, and older rows without one whose run directory is
/// local but not under this home. A daemon booted on a copy of the database
/// would otherwise attach to them with the copied token, replay their
/// outboxes, and stop their process groups. An older row of a remote kernel
/// can't be told apart and is kept. Answers how many went.
pub fn disown(storage: store.Store) -> Result(Int, String) {
  let home = settings.home()
  let runs = home <> "/run/"
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(ensure(db))
      use foreign <- result.try(
        link_sql.disown(db: db, param: runs, home: Some(home))
        |> result.map(
          list.map(_, fn(row) {
            let session = row.session
            let kernel = row.kernel
            #(session, kernel)
          }),
        ),
      )
      use _ <- result.try(
        list.try_each(foreign, fn(row) { forget_kernel(db, row.0, row.1) }),
      )
      use _ <- result.try(link_sql.delete_foreign_orphans(
        db: db,
        param: runs,
        home: Some(home),
      ))
      Ok(list.length(foreign))
    })
  })
}

/// Forget one kernel: its row, its outbox, and its call ledger.
pub fn forget(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      forget_kernel(db, record.session, record.kernel)
    })
  })
}

fn forget_kernel(
  db: sqlight.Connection,
  session: String,
  kernel: String,
) -> Result(Nil, String) {
  use _ <- result.try(link_sql.forget_kernel(db:, kernel:))
  let changes = [
    link_sql.delete_kernel_outbox,
    link_sql.delete_published_stage,
    link_sql.delete_kernel_link,
  ]
  list.try_each(changes, fn(change) { change(db, session, kernel) })
}

/// Let go of a kernel no attach could reach and none proved gone: its row
/// moves to `kernel_orphans`, so the session's next open boots a fresh kernel
/// and the maintenance sweep ends this one at the idle limit.
fn orphan(storage: store.Store, record: Record) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(ensure(db))
      use _ <- result.try(record_orphan(db, record.session, record.kernel))
      forget_kernel(db, record.session, record.kernel)
    })
  })
}

fn orphan_replaced(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use kernels <- result.try(link_sql.published_kernel(db: db, session: session))
  list.try_each(kernels, record_orphan(db, session, _))
}

fn record_orphan(
  db: sqlight.Connection,
  session: String,
  kernel: String,
) -> Result(Nil, String) {
  link_sql.record_orphan(
    db: db,
    orphaned_at: albedo_clock.system_ms(),
    session: session,
    kernel: kernel,
  )
}

/// Every orphaned kernel with the system time it was let go, newest first.
pub fn orphans(storage: store.Store) -> List(#(Record, Int)) {
  store.reading(storage, fn(db) {
    link_sql.orphans(db:)
    |> result.map(
      list.map(_, fn(row) {
        #(
          link_sql.KernelRow(
            row.session,
            row.kernel,
            "",
            row.run_dir,
            row.cwd,
            "",
            0,
            row.owned,
          ),
          row.orphaned_at,
        )
      }),
    )
  })
  |> result.unwrap([])
}

/// The jobs of the session's orphaned kernels its next kernel has not been
/// told about, or None when there are none. A new kernel's record marks them
/// told.
pub fn orphaned(
  storage: store.Store,
  session: String,
) -> Option(List(#(String, String))) {
  case store.reading(storage, link_sql.orphaned(db: _, session:)) {
    Ok([]) | Error(_) -> None
    Ok(encoded) -> Some(list.flat_map(encoded, owned_jobs))
  }
}

pub fn forget_orphan(
  storage: store.Store,
  record: Record,
) -> Result(Nil, String) {
  store.writing(storage, link_sql.forget_orphan(db: _, kernel: record.kernel))
}

/// The callbacks for one recorded kernel.
pub fn bind(storage: store.Store, record: Record) -> Link {
  Link(
    persist: fn(seq, frame, acked, cell) {
      logged(persist(storage, record, seq, frame, acked, cell))
    },
    ack: fn(upto) { log(ack(storage, record, upto)) },
    number: record_frame_number(storage, record, _),
    renumber: fn(from, by) { logged(renumber(storage, record, from, by)) },
    pending: fn() { pending(storage, record) },
    call: call(storage, record, _),
    reply: fn(id, seq, frame, acked) {
      logged(reply(storage, record, id, seq, frame, acked))
    },
    read_media: fn(cell, receipt) {
      cell_media.read(storage, record.session, cell, receipt)
    },
    record: fn(fields) { log(identify(storage, record, fields)) },
    forget: fn() { forget(storage, record) },
    own: fn(groups) { log(own(storage, record, groups)) },
    orphan: fn() { orphan(storage, record) },
    lose: lose_current_record(storage, record, _),
  )
}

fn lose_current_record(
  storage: store.Store,
  record: Record,
  reason: Option(String),
) -> Nil {
  let current = find(storage, record.session) |> option.unwrap(record)
  lose_with_reason(storage, current, reason)
}

fn logged(outcome: Result(Nil, String)) -> Result(Nil, String) {
  log(outcome)
  outcome
}

/// The job groups the kernel owns now, by job id.
fn own(
  storage: store.Store,
  record: Record,
  groups: String,
) -> Result(Nil, String) {
  store.writing(storage, link_sql.own(
    db: _,
    groups: groups,
    kernel: record.kernel,
  ))
}

fn log(outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(_) -> Nil
    Error(reason) -> env_log.warning("kernel link: " <> reason)
  }
}

fn insert(
  db: sqlight.Connection,
  record: Record,
  seq: Int,
  frame: String,
) -> Result(Nil, String) {
  // A forgotten kernel must not get an outbox back while closing.
  use _ <- result.try(link_sql.insert_outbox(
    db:,
    session: record.session,
    kernel: record.kernel,
    seq:,
    frame:,
  ))
  use _ <- result.try(link_sql.count_sent(db:, seq:, kernel: record.kernel))
  link_sql.trim_outbox(db:, session: record.session, kernel: record.kernel)
}

/// A frame numbered `seq` went out without a saved copy, as the reply to a
/// replayable call does. The kernel will drop any later frame numbered at or
/// below it, so the next daemon must number on from here.
fn record_frame_number(
  storage: store.Store,
  record: Record,
  seq: Int,
) -> Result(Nil, String) {
  store.query(storage, link_sql.count_sent(db: _, seq:, kernel: record.kernel))
  |> logged
}

/// Moves the frames numbered `from` or later, and the record of the last
/// seq sent, up by `by`. A daemon numbered them from a record that lagged
/// what the kernel had seen, before the kernel's hello said so; none of
/// them was written. Saved replies among them keep their call's claim.
/// Frames, claims, and the counter move in one transaction.
pub fn renumber(
  storage: store.Store,
  record: Record,
  from: Int,
  by: Int,
) -> Result(Nil, String) {
  let session = record.session
  let kernel = record.kernel
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      // Through negative seqs, so no row meets another's old number.
      use _ <- result.try(link_sql.renumber_negative(
        db:,
        session:,
        kernel:,
        delta: by,
        start: from,
      ))
      use _ <- result.try(link_sql.renumber_restore(db:, session:, kernel:))
      use _ <- result.try(link_sql.renumber(
        db: db,
        reply_seq: Some(by),
        kernel: record.kernel,
        reply_seq_2: from,
      ))
      link_sql.renumber_sent(db:, delta: by, first: from, kernel:)
    })
  })
}

pub fn persist(
  storage: store.Store,
  record: Record,
  seq: Int,
  frame: String,
  acked: Int,
  cell: Option(#(String, String)),
) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(forget_acked(db, record, acked))
      use _ <- result.try(case cell {
        Some(#(id, source)) -> {
          let #(source, source_frame) = packed.text(source)
          journal_sql.begin_named(
            db: db,
            id: Some(id),
            session: record.session,
            source:,
            source_frame:,
          )
        }
        None -> Ok(Nil)
      })
      insert(db, record, seq, frame)
    })
  })
}

/// The kernel has every frame up to `upto`; so the calls those replies
/// answered can never be replayed again either.
pub fn ack(
  storage: store.Store,
  record: Record,
  upto: Int,
) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() { forget_acked(db, record, upto) })
  })
}

/// An acknowledgment needs no commit of its own: a frame kept past it is
/// resent on the next attach, and the kernel drops frames it has seen.
fn forget_acked(
  db: sqlight.Connection,
  record: Record,
  upto: Int,
) -> Result(Nil, String) {
  use <- bool.guard(upto <= 0, Ok(Nil))
  use _ <- result.try(link_sql.forget_acked(
    db: db,
    session: record.session,
    kernel: record.kernel,
    seq: upto,
  ))
  link_sql.delete_acknowledged_calls(
    db: db,
    kernel: record.kernel,
    reply_seq: upto,
  )
}

/// Unacknowledged frames, oldest first.
pub fn pending(
  storage: store.Store,
  record: Record,
) -> Result(List(#(Int, String)), String) {
  store.reading(storage, fn(connection) {
    link_sql.pending(
      db: connection,
      session: record.session,
      kernel: record.kernel,
    )
    |> result.map(
      list.map(_, fn(row) {
        let seq = row.seq
        let frame = row.cast
        #(seq, frame)
      }),
    )
  })
}

/// Claim a host call id. The first claim runs the call; a later one finds
/// its reply on the way, or an earlier daemon's unanswered start. A call
/// still running in this daemon never reaches here: the port owner keeps
/// those in memory.
pub fn call(storage: store.Store, record: Record, id: String) -> CallState {
  let claimed =
    store.query(storage, fn(db) {
      link_sql.call(db: db, kernel: record.kernel, call: id)
    })
  case claimed {
    Ok([_]) -> Fresh
    Error(_) -> Unavailable
    Ok(_) ->
      case
        store.reading(storage, link_sql.call_reply_state(
          db: _,
          session: record.session,
          kernel: record.kernel,
          call: id,
        ))
      {
        Ok([link_sql.CallReplyStateRow(Some(_), kept)]) if kept != 0 -> Answered
        Ok([link_sql.CallReplyStateRow(Some(_), _)]) -> Dropped
        Ok(_) -> Unknown
        Error(_) -> Unavailable
      }
  }
}

/// Persist a call's reply frame and mark the call answered, together.
pub fn reply(
  storage: store.Store,
  record: Record,
  id: String,
  seq: Int,
  frame: String,
  acked: Int,
) -> Result(Nil, String) {
  store.query(storage, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(forget_acked(db, record, acked))
      use _ <- result.try(insert(db, record, seq, frame))
      link_sql.reply(
        db: db,
        kernel: record.kernel,
        call: id,
        reply_seq: Some(seq),
      )
    })
  })
}

/// What the kernel's hello said about itself: process identity and epoch.
fn identify(
  storage: store.Store,
  record: Record,
  fields: Dynamic,
) -> Result(Nil, String) {
  let decoder = {
    use pid <- decode.optional_field("pid", None, decode.optional(decode.int))
    use pgid <- decode.optional_field("pgid", None, decode.optional(decode.int))
    use leader <- decode.optional_field(
      "leader",
      None,
      decode.optional(decode.string),
    )
    use epoch <- decode.optional_field("epoch", 0, decode.int)
    decode.success(#(pid, pgid, leader, epoch))
  }
  use #(pid, pgid, leader, epoch) <- result.try(
    decode.run(fields, decoder)
    |> result.replace_error("invalid kernel identity"),
  )
  store.writing(storage, link_sql.identify(
    db: _,
    pid:,
    pgid:,
    leader:,
    epoch:,
    kernel: record.kernel,
  ))
}

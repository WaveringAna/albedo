//// Cell source and terminal results survive kernel loss. Never replay automatically.

import albedo/generated/sql/kernel/journal_sql
import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/kernel/cell_metrics
import albedo/kernel/execution/cell_output
import albedo/kernel/protocol/cell_status
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_bytes/ids
import albedo_bytes/packed
import albedo_bytes/term
import albedo_clock
import albedo_json/fields
import albedo_model as types
import albedo_sdk/images
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Cell {
  Cell(
    id: String,
    session: String,
    source: String,
    started: Bool,
    parent: Option(String),
    outcome: Option(Result(python.Outcome, python.Error)),
  )
}

/// started is committed before evaluation. An unfinished started cell has unknown effects.
pub fn initialise(ledger: storage.Storage) -> Result(Nil, String) {
  storage.query(ledger, fn(db) {
    use _ <- result.try(journal_sql.create_journal_tables(db: db))
    use _ <- result.try(journal_sql.add_cells_start_call(db: db))
    use _ <- result.try(journal_sql.add_cell_storage(db:))
    journal_sql.expire_media(db:, now: albedo_clock.system_ms())
  })
}

pub fn begin(
  ledger: storage.Storage,
  session: String,
  code: String,
) -> Result(String, String) {
  begin_named(ledger, ids.random_hex(16), session, code)
}

/// The id a tool call's cell is saved under, without saving it: the cell is
/// written with the frame that executes it, or by `settle` when it never ran.
pub fn name_call(
  ledger: storage.Storage,
  session: String,
  call_id: String,
  code: String,
) -> Result(String, String) {
  use _ <- result.try(within_limit(code))
  let primary = session <> "/" <> call_id
  case exists(ledger, primary) {
    True -> Ok(primary <> "-" <> ids.random_hex(16))
    False -> Ok(primary)
  }
}

/// Whether a cell with this id already exists in storage.
fn exists(ledger: storage.Storage, id: String) -> Bool {
  case
    storage.reading(ledger, fn(connection) {
      journal_sql.exists(db: connection, id: id)
    })
  {
    Ok([_]) -> True
    _ -> False
  }
}

fn begin_named(
  ledger: storage.Storage,
  id: String,
  session: String,
  code: String,
) -> Result(String, String) {
  use _ <- result.try(within_limit(code))
  let #(source, source_frame) = packed.text(code)
  storage.writing(ledger, journal_sql.begin_named(
    db: _,
    id: Some(id),
    session: session,
    source:,
    source_frame:,
  ))
  |> result.map(fn(_) { id })
}

pub fn finish(
  ledger: storage.Storage,
  id: String,
  outcome: Result(python.Outcome, python.Error),
) -> Result(Nil, String) {
  storage.query(ledger, fn(db) {
    store.transaction(db, fn() { finish_in(ledger, db, id, outcome) })
  })
  |> result.map(fn(_) { count_settled(outcome) })
}

fn finish_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  id: String,
  outcome: Result(python.Outcome, python.Error),
) -> Result(Nil, String) {
  use saved <- result.try(case outcome {
    Ok(finished) ->
      images.store_images(host(ledger), db, finished.images)
      |> result.map(fn(stored) {
        Ok(python.Outcome(..finished, images: stored))
      })
    Error(_) -> Ok(outcome)
  })
  use rows <- result.try(journal_sql.finish_in(
    db: db,
    payload: Some(cell_codec.pack(saved)),
    id: id,
  ))
  case rows {
    [_] -> journal_sql.clear_media(db:, cell: id)
    _ -> Error(already_finished)
  }
}

/// Why `settle` refused an outcome: the journal holds one for the cell already.
pub const already_finished = "cell already finished or missing"

/// Only `cells.finish` knows the saved parent without another journal read.
pub fn settle_saved(
  ledger: storage.Storage,
  cell: Cell,
  report: python.Report,
) -> Result(Nil, String) {
  settle_report(ledger, cell.id, Ok(report), [], None, cell.parent)
}

/// Record how an execution ended, unless it has not: a cell that outlived
/// its deadline while out of reach, or returns early as backgrounded, stays
/// started until the kernel records its final result. `traces` (cell id and
/// trace) are saved in the same commit, and so is the cell itself (session,
/// source) when `unsaved` names one that may not have reached the kernel.
pub fn settle(
  ledger: storage.Storage,
  id: String,
  report: Result(python.Report, python.Error),
  traces: List(#(String, Dynamic)),
  unsaved: Option(#(String, String)),
) -> Result(Nil, String) {
  settle_report(ledger, id, report, traces, unsaved, None)
}

fn settle_report(
  ledger: storage.Storage,
  id: String,
  report: Result(python.Report, python.Error),
  traces: List(#(String, Dynamic)),
  unsaved: Option(#(String, String)),
  parent: Option(String),
) -> Result(Nil, String) {
  let outcome = result.map(report, fn(reply) { reply.outcome })
  let finished = case outcome {
    Error(python.Detached) -> False
    Ok(python.Outcome(status: cell_status.Backgrounded, ..)) -> False
    _ -> True
  }
  use <- bool.guard(!finished && traces == [] && unsaved == None, Ok(Nil))
  storage.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(case unsaved {
        Some(#(session, source)) -> {
          let #(source, source_frame) = packed.text(source)
          journal_sql.settle(
            db: db,
            id: Some(id),
            session: session,
            source:,
            source_frame:,
          )
        }
        None -> Ok(Nil)
      })
      use _ <- result.try(case finished {
        True -> finish_in(ledger, db, id, outcome)
        False -> Ok(Nil)
      })
      list.try_each(traces, fn(trace) { save_trace_in(db, trace.0, trace.1) })
    })
  })
  |> result.map(fn(_) {
    count_settled(outcome)
    case report, parent {
      // A nested rerun shares its enclosing execution's counters.
      Ok(python.Report(observation: None, ..)), Some(_) if finished ->
        metrics.count(metric.BindingNested)
      Ok(reply), _ if finished -> cell_metrics.record(reply.observation)
      _, _ -> Nil
    }
  })
}

// Only the first successful finish commits. Count outside the transaction,
// after trace writes too: a failed trace rolls the outcome back.
fn count_settled(outcome: Result(python.Outcome, python.Error)) -> Nil {
  case outcome {
    Error(python.Detached) -> Nil
    Error(_) -> metrics.count(metric.SettledUnavailable)
    Ok(finished) ->
      case finished.status {
        cell_status.Backgrounded -> Nil
        cell_status.Succeeded -> metrics.count(metric.SettledSuccess)
        cell_status.Failed -> metrics.count(metric.SettledError)
        cell_status.Interrupted -> metrics.count(metric.SettledInterrupted)
      }
  }
}

/// Finds the newest cell for a tool call: exact base id, or the newest
/// suffixed cell when a provider reuses tool call ids across turns.
pub fn find_call(
  ledger: storage.Storage,
  base_id: String,
) -> Result(Cell, String) {
  use row <- result.try(
    storage.reading(ledger, fn(db) {
      // A range lets the primary key find the suffixed cells.
      journal_sql.newest_call_cell(
        db:,
        base: base_id,
        lower: base_id <> "-",
        upper: base_id <> ".",
      )
    })
    |> albedo_sqlite.first(missing: "cell not found"),
  )
  cell_from_row(ledger, row)
}

/// The cell `id`. Its session's journal is that session's history, so a
/// handle bound to another session needs the capability
/// (`capability.session_functions`).
pub fn get(ledger: storage.Storage, id: String) -> Result(Cell, String) {
  use row <- result.try(
    storage.reading(ledger, journal_sql.get(db: _, id:))
    |> albedo_sqlite.first(missing: "cell not found"),
  )
  cell_from_row(ledger, row)
}

fn cell_from_row(
  ledger: storage.Storage,
  row: journal_sql.CellRow,
) -> Result(Cell, String) {
  let journal_sql.CellRow(id:, session:, payload:, started:, parent:, ..) = row
  let started = started != 0
  use _ <- result.try(permitted(ledger, "get", session))
  use source <- result.try(read_source(row.source, row.source_frame))
  case payload {
    None -> Ok(Cell(id, session, source, started, parent, None))
    Some(payload) ->
      // The permit above authorized this cell's session, so its images read
      // through the host: a handle bound to the session without `History`
      // would get a reader that always fails.
      cell_codec.unpack(payload, images.reader(host(ledger)))
      |> result.replace_error("invalid or unsupported cell payload")
      |> result.try(fn(outcome) {
        use restored <- result.map(cell_output.restore(
          outcome,
          row.output_hash,
          row.output_row,
        ))
        Cell(id, session, source, started, parent, Some(restored))
      })
  }
}

/// This session's started cells that never recorded an end: still running,
/// or ended with their kernel. Newest first, as `(id, source)`.
pub fn unfinished(
  ledger: storage.Storage,
  session: String,
) -> Result(List(#(String, String)), String) {
  use _ <- result.try(permitted(ledger, "unfinished", session))
  use rows <- result.try(
    storage.reading(ledger, journal_sql.unfinished(db: _, session:)),
  )
  list.try_map(rows, fn(row) {
    use source <- result.map(read_source(row.source, row.source_frame))
    #(row.id, source)
  })
}

fn read_source(
  source: String,
  frame: Option(BitArray),
) -> Result(String, String) {
  packed.read_text(source, frame) |> result.replace_error("invalid cell source")
}

/// This session's cells, newest first, at most `limit` of them.
pub fn recent(
  ledger: storage.Storage,
  session: String,
  limit: Int,
) -> Result(List(Cell), String) {
  use _ <- result.try(permitted(ledger, "recent", session))
  use rows <- result.try(
    storage.reading(ledger, journal_sql.recent(db: _, session:, limit:)),
  )
  list.try_map(rows, cell_from_row(ledger, _))
}

/// Marks a saved cell started for the kernel's host call `call`. The same
/// call asking again (a kernel resending it after a reattach or a daemon
/// restart) is answered again; any other start of a started cell is refused,
/// so a cell's code never runs twice.
pub fn mark_started(
  ledger: storage.Storage,
  id: String,
  call: Option(String),
) -> Result(Nil, String) {
  use rows <- result.try(
    storage.query(ledger, journal_sql.mark_started(db: _, id:, call:)),
  )
  case rows {
    [_] -> Ok(Nil)
    _ -> Error("cell already started or unavailable")
  }
}

/// Cell source never exceeds 1 MiB, saved or rewritten.
fn within_limit(source: String) -> Result(Nil, String) {
  use <- bool.guard(
    when: string.code_unit_size(source) > 1_048_576,
    return: Error("cell source exceeds 1 MiB"),
  )
  Ok(Nil)
}

fn rewritten(
  original: Cell,
  replacements: List(#(String, String)),
) -> Result(String, String) {
  list.try_fold(replacements, original.source, fn(source, replacement) {
    let #(old, new) = replacement
    use _ <- result.try(case old {
      "" -> Error("replacement requires nonempty old text")
      _ -> Ok(Nil)
    })
    use changed <- result.try(case string.split(source, old) {
      [before, after] -> Ok(before <> new <> after)
      [_] -> Error(missed(source, old))
      _ ->
        Error("replacement must match exactly once; inspect cells.read first")
    })
    use _ <- result.try(within_limit(changed))
    Ok(changed)
  })
}

/// The error for old text the cell does not contain, naming a difference in
/// whitespace alone when that is all that separates them.
fn missed(source: String, old: String) -> String {
  let base = "replacement must match exactly once; inspect cells.read first"
  case string.contains(squash(source), squash(old)) {
    True ->
      base
      <> ". The text is there, but whitespace differs (indentation, tabs,"
      <> " trailing spaces or line endings)"
    False -> base
  }
}

fn squash(text: String) -> String {
  text
  |> string.replace("\r", " ")
  |> string.replace("\t", " ")
  |> string.replace("\n", " ")
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
  |> string.join(" ")
}

/// The rewritten source of a dry run: nothing is saved and nothing may execute.
pub fn draft(
  ledger: storage.Storage,
  id: String,
  replacements: List(#(String, String)),
) -> Result(String, String) {
  use original <- result.try(get(ledger, id))
  rewritten(original, replacements)
}

/// Exact sequential replacements produce a new immutable cell, never change the original.
pub fn prepare(
  ledger: storage.Storage,
  id: String,
  replacements: List(#(String, String)),
  allow_partial: Bool,
) -> Result(Cell, String) {
  prepare_with_source(ledger, id, replacements, allow_partial)
  |> result.map(fn(saved) { saved.0 })
}

/// Return whether the source had error status for the kernel to echo.
/// A source still running then may have a different status by finish time.
pub fn prepare_with_source(
  ledger: storage.Storage,
  id: String,
  replacements: List(#(String, String)),
  allow_partial: Bool,
) -> Result(#(Cell, Bool), String) {
  use original <- result.try(get(ledger, id))
  use _ <- result.try(case original.started && !allow_partial {
    True ->
      Error(
        "cell execution started; inspect side effects, then use allow_partial=True to explicitly permit replay",
      )
    False -> Ok(Nil)
  })
  use source <- result.try(rewritten(original, replacements))
  let new_id = ids.random_hex(16)
  let #(plain, source_frame) = packed.text(source)
  use _ <- result.try(
    storage.writing(ledger, journal_sql.prepare(
      db: _,
      id: Some(new_id),
      session: original.session,
      source: plain,
      source_frame:,
      parent: Some(id),
    )),
  )
  metrics.count(metric.RerunSaved)
  let failed = case original.outcome {
    Some(Ok(python.Outcome(status: cell_status.Failed, ..))) -> {
      metrics.count(metric.RerunAfterFailure)
      True
    }
    _ -> False
  }
  Ok(#(Cell(new_id, original.session, source, False, Some(id), None), failed))
}

fn save_trace_in(
  db: sqlight.Connection,
  id: String,
  value: Dynamic,
) -> Result(Nil, String) {
  use trace <- result.try(
    public_trace(value) |> result.replace_error("invalid cell trace"),
  )
  journal_sql.save_trace_in(
    db: db,
    id: Some(id),
    payload: cell_codec.pack_trace(trace),
  )
}

pub fn trace(ledger: storage.Storage, id: String) -> Option(Json) {
  saved_trace(ledger, id) |> option.map(types.encode_value)
}

/// The public trace saved for cell `id`. `None` as well
/// when the handle may not read the cell's session.
pub fn saved_trace(ledger: storage.Storage, id: String) -> Option(Dynamic) {
  storage.reading(ledger, fn(connection) {
    journal_sql.saved_trace(db: connection, id: id)
    |> result.map(
      list.map(_, fn(row) {
        let payload = row.payload
        let session = row.session
        #(payload, session)
      }),
    )
  })
  |> result.replace_error(Nil)
  |> result.try(list.first)
  |> result.try(fn(row) {
    permitted(ledger, "saved_trace", row.1)
    |> result.replace_error(Nil)
    |> result.try(fn(_) { cell_codec.unpack_trace(row.0) })
    |> result.try(public_trace)
  })
  |> option.from_result
}

/// Delivery observations belong to `cells.trace`, not the public ToolTrace.
/// Apply this to both journal rows and fork snapshots before sizing or copying.
pub fn history_trace() -> decode.Decoder(Dynamic) {
  use values <- decode.map(decode.dict(decode.string, decode.dynamic))
  values
  |> dict.drop(private_fields)
  |> term.to_dynamic
}

const private_fields = [
  "delivery", "delivery_truncated", "delivery_late", "delivery_json_v1",
]

// A v1 reader can publish the entire stored map. Also filter legacy or
// replayed payloads that arrived with private keys inside the trace.
fn public_trace(trace: Dynamic) -> Result(Dynamic, Nil) {
  use <- bool.guard(
    list.all(private_fields, fields.absent(trace, _)),
    Ok(trace),
  )
  decode.run(trace, history_trace()) |> result.replace_error(Nil)
}

/// History captures retrieve the selected cells on their existing connection.
/// A missing journal table is absence; a failed read or corrupt trace is an
/// error, so the caller cannot install an incomplete successful snapshot.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn traces_in(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(#(String, Dynamic)), String) {
  use <- bool.guard(when: ids == [], return: Ok([]))
  use tables <- result.try(journal_sql.traces_in(db: db))
  use <- bool.guard(when: tables == [], return: Ok([]))
  use rows <- result.try(journal_sql.selected_traces(
    db:,
    ids: json.to_string(json.array(ids, json.string)),
  ))
  list.try_map(rows, fn(row) {
    cell_codec.unpack_trace(row.payload)
    |> result.try(public_trace)
    |> result.map(fn(value) { #(row.id, value) })
    |> result.replace_error("invalid saved cell trace")
  })
}

/// The host handle over `ledger`'s store, for the image work this module does
/// for a cell its caller already saved or may read.
fn host(ledger: storage.Storage) -> storage.Storage {
  storage.host(storage.ledger(ledger))
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo/kernel/journal", function, session)
}

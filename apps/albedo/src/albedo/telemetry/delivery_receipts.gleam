//// A late helper result is a temporary observation, not a change to the
//// original timeout. The metrics registry owns the anonymous ETS table.
//// A collision loses a receipt, never joins it to another call or session.

import albedo_bytes/scalars
import albedo_bytes/term
import albedo_clock
import albedo_json/fields
import albedo_model
import albedo_protect
import albedo_sdk/helper_trace.{type Late, type Work}
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const slots = 256

const session_bytes = 256

const id_bytes = 1024

const report_bytes = 8192

const lifetime_ms = 600_000

const max_serial = 9_223_372_036_854_775_807

pub opaque type Table {
  Table(rows: Rows(Receipt), reports: Rows(Report), now_ms: fn() -> Int)
}

type Rows(a)

type Report {
  Report(session: String, id: String, expires: Int, body: String)
}

type TableOption {
  Public
}

type Receipt {
  Receipt(
    session: String,
    serial: Int,
    expires: Int,
    late: Late,
    elapsed_us: Int,
    work: Option(Work),
  )
}

pub fn new() -> Table {
  new_with_clock(albedo_clock.monotonic_ms)
}

@internal
pub fn new_with_clock(now_ms: fn() -> Int) -> Table {
  Table(
    ets_new(atom.create("albedo_delivery_receipts"), [Public]),
    ets_new(atom.create("albedo_delivery_reports"), [Public]),
    now_ms,
  )
}

/// Keep only a copied, bounded diagnostic envelope. The kernel supplies a
/// separate field on the trace frame so even an old journal reader (or a
/// daemon reconnecting after downgrade) gets only the public trace.
pub fn remember(table: Table, session: String, frame: Dynamic) -> Nil {
  case fields.string(frame, "delivery_json_v1"), fields.string(frame, "id") {
    Ok(body), Ok(id) -> {
      use <- bool.guard(
        session == ""
          || id == ""
          || body == ""
          || string.code_unit_size(session) > session_bytes
          || string.code_unit_size(id) > id_bytes
          || string.code_unit_size(body) > report_bytes,
        Nil,
      )
      let report =
        Report(
          scalars.take_bytes(session, session_bytes),
          scalars.take_bytes(id, id_bytes),
          table.now_ms() + lifetime_ms,
          scalars.take_bytes(body, report_bytes),
        )
      let _written =
        albedo_protect.rescue(fn() {
          insert(table.reports, #(slot(id, slots), report))
        })
      Nil
    }
    _, _ -> Nil
  }
}

/// The caller has already authorized the saved trace. A cached diagnostic
/// alone never establishes that a cell exists, finished or belongs to us.
pub fn read(
  table: Table,
  session: String,
  id: String,
  trace: Dynamic,
) -> json.Json {
  let value =
    albedo_protect.rescue(fn() {
      case lookup(table.reports, slot(id, slots)) {
        [#(_, report)] if report.id == id && report.session == session -> {
          use <- bool.guard(table.now_ms() >= report.expires, trace)
          attach(trace, report.body) |> result.unwrap(trace)
        }
        _ -> trace
      }
    })
  enrich(table, session, result.unwrap(value, trace))
}

fn attach(trace: Dynamic, body: String) -> Result(Dynamic, Nil) {
  use report <- result.try(
    json.parse(body, decode.dynamic) |> result.replace_error(Nil),
  )
  use entries <- result.try(fields.list(report, "delivery"))
  use <- fields.require(entries != [] && list.length(entries) <= 16)
  let trace = maps_put("delivery", entries, trace)
  case fields.bool_or(report, "delivery_truncated", False) {
    Ok(True) -> Ok(maps_put("delivery_truncated", True, trace))
    _ -> Ok(trace)
  }
}

pub fn put(
  table: Table,
  session: String,
  serial: Int,
  late: Late,
  elapsed_us: Int,
  work: Option(Work),
) -> Nil {
  // Refuse rather than truncate an identity. Copy even a short sub-binary.
  use <- bool.guard(
    session == ""
      || string.code_unit_size(session) > session_bytes
      || serial <= 0
      || serial > max_serial,
    Nil,
  )
  let receipt =
    Receipt(
      scalars.take_bytes(session, session_bytes),
      serial,
      table.now_ms() + lifetime_ms,
      late,
      elapsed_us,
      work,
    )
  // The registry can stop while a helper still has a callback.
  let _written =
    albedo_protect.rescue(fn() {
      insert(table.rows, #(serial % slots, receipt))
    })
  Nil
}

/// The caller has already authorized the saved trace for `session`.
/// Never take session identity from the trace, or alter any saved field.
pub fn enrich(table: Table, session: String, trace: Dynamic) -> json.Json {
  albedo_protect.rescue(fn() { overlay(table, session, trace) })
  |> result.unwrap(trace)
  |> albedo_model.encode_value
}

fn overlay(table: Table, session: String, trace: Dynamic) -> Dynamic {
  use <- bool.guard(!fields.absent(trace, "delivery_late"), trace)
  let late =
    fields.list(trace, "delivery")
    |> result.unwrap([])
    |> list.take(16)
    |> list.filter_map(receipt_for(table, session, _))
  case late {
    [] -> trace
    _ -> maps_put("delivery_late", late, trace)
  }
}

fn receipt_for(
  table: Table,
  session: String,
  entry: Dynamic,
) -> Result(Dynamic, Nil) {
  use <- fields.require(fields.string(entry, "phase") == Ok("timeout"))
  use serial <- result.try(fields.int(entry, "serial"))
  use <- fields.require(serial > 0 && serial <= max_serial)
  case lookup(table.rows, serial % slots) {
    [#(_, receipt)] if receipt.serial == serial && receipt.session == session -> {
      use <- fields.require(table.now_ms() < receipt.expires)
      Ok(late_value(receipt))
    }
    _ -> Error(Nil)
  }
}

fn late_value(receipt: Receipt) -> Dynamic {
  let outcome = case receipt.late {
    helper_trace.LateSuccess -> "success"
    helper_trace.LateError -> "error"
    helper_trace.Evicted -> "evicted"
  }
  let extra = case receipt.work {
    None -> []
    Some(work) -> [#("work", work_value(work))]
  }
  dict.from_list([
    #("serial", dynamic.int(receipt.serial)),
    #("outcome", dynamic.string(outcome)),
    #("elapsed_us", dynamic.int(receipt.elapsed_us)),
    ..extra
  ])
  |> term.to_dynamic
}

pub fn encode_work(work: Work) -> json.Json {
  albedo_model.encode_value(work_value(work))
}

fn work_value(work: Work) -> Dynamic {
  dict.from_list([
    #("elapsed_us", work.elapsed_us),
    #("requests", work.requests),
    #("rate_limits", work.rate_limits),
    #("backoff_us", work.backoff_us),
  ])
  |> term.to_dynamic
}

// The successful delivery field read establishes a map. Add one key
// directly without enumerating or decoding any of its other fields.
@external(erlang, "maps", "put")
fn maps_put(key: String, value: a, map: Dynamic) -> Dynamic

@external(erlang, "erlang", "phash2")
fn slot(id: String, range: Int) -> Int

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(TableOption)) -> Rows(a)

@external(erlang, "ets", "insert")
fn insert(rows: Rows(a), row: #(Int, a)) -> Bool

@external(erlang, "ets", "lookup")
fn lookup(rows: Rows(a), slot: Int) -> List(#(Int, a))

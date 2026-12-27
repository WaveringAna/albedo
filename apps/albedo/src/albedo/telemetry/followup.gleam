//// One pending observation per session, consumed by its next selected call.
//// A hash collision can displace an observation but cannot join two sessions.
//// Only the registry owns this anonymous table; no history or expiry sweep.

import albedo_bytes/scalars
import albedo_protect
import gleam/bool
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Table

pub type Cause {
  Discord
  Agents
}

pub type Usage {
  Reported(input: Int, output: Int)
  Missing
  WriteFailed
}

pub type Match {
  Match(
    cause: Cause,
    serial: Int,
    reported: Int,
    missing: Int,
    failed: Int,
    input: Int,
    output: Int,
  )
}

pub type Loss {
  Displaced
  Expired
  Contended
}

const slots = 1024

const session_bytes = 256

const lifetime_ms = 300_000

const max_count = 9_223_372_036_854_775_807

type Marker {
  Marker(session: String, expires: Int, totals: Match)
}

type Row =
  #(Int, Marker)

type Change {
  Arm(Marker)
  Take
  Record(Usage)
}

pub fn new() -> Table {
  table(atom.create("albedo_followup"), [Public])
}

/// Start a fresh window even when a previous observation is lost. Count
/// oversized IDs as displaced rather than truncating them to a shared key.
pub fn arm(
  table: Table,
  session: String,
  cause: Cause,
  serial: Int,
  now: Int,
) -> Option(Loss) {
  use <- bool.guard(
    string.code_unit_size(session) > session_bytes,
    Some(Displaced),
  )
  let marker =
    Marker(
      scalars.take_bytes(session, session_bytes),
      now + lifetime_ms,
      Match(cause, serial, 0, 0, 0, 0, 0),
    )
  change(table, session, now, Arm(marker)) |> loss
}

pub fn take(
  table: Table,
  session: String,
  now: Int,
) -> Result(Option(Match), Loss) {
  change(table, session, now, Take)
}

pub fn record(
  table: Table,
  session: String,
  usage: Usage,
  now: Int,
) -> Option(Loss) {
  change(table, session, now, Record(usage)) |> loss
}

fn loss(outcome: Result(Option(Match), Loss)) -> Option(Loss) {
  case outcome {
    Ok(_) -> None
    Error(reason) -> Some(reason)
  }
}

fn change(
  table: Table,
  session: String,
  now: Int,
  event: Change,
) -> Result(Option(Match), Loss) {
  use <- bool.guard(string.code_unit_size(session) > session_bytes, Ok(None))
  // A stale registry handle after owner exit must not fail the observed call.
  albedo_protect.rescue(fn() {
    update(table, phash2(session, slots), session, now, event, 8)
  })
  |> result.unwrap(Error(Contended))
}

// Compare the entire row at a fixed ETS key. A losing writer has to read
// again: its original request totals or even the session may now be stale.
fn update(
  table: Table,
  slot: Int,
  session: String,
  now: Int,
  event: Change,
  attempts: Int,
) -> Result(Option(Match), Loss) {
  case step(table, slot, session, now, event) {
    Error(Contended) if attempts > 1 ->
      update(table, slot, session, now, event, attempts - 1)
    outcome -> outcome
  }
}

fn step(
  table: Table,
  slot: Int,
  session: String,
  now: Int,
  event: Change,
) -> Result(Option(Match), Loss) {
  case event, lookup(table, slot) {
    Arm(marker), [] -> commit(insert_new(table, #(slot, marker)), Ok(None))
    Arm(marker), [old, ..] -> {
      let reason = case now >= old.1.expires {
        True -> Expired
        False -> Displaced
      }
      commit(replace(table, old, marker), Error(reason))
    }
    _, [] -> Ok(None)
    _, [old, ..] if old.1.session != session -> Ok(None)
    _, [old, ..] if now >= old.1.expires ->
      commit(remove(table, old), Error(Expired))
    Take, [old, ..] -> commit(remove(table, old), Ok(Some(old.1.totals)))
    Record(usage), [old, ..] -> {
      let marker = Marker(..old.1, totals: add(old.1.totals, usage))
      commit(replace(table, old, marker), Ok(None))
    }
  }
}

fn commit(
  changed: Bool,
  outcome: Result(Option(Match), Loss),
) -> Result(Option(Match), Loss) {
  use <- bool.guard(!changed, Error(Contended))
  outcome
}

fn add(totals: Match, usage: Usage) -> Match {
  case usage {
    Reported(input, output)
      if input >= 0 && output >= 0 && input <= max_count && output <= max_count
    ->
      Match(
        ..totals,
        reported: int.min(max_count, totals.reported + 1),
        input: int.min(max_count, totals.input + input),
        output: int.min(max_count, totals.output + output),
      )
    Missing | Reported(..) ->
      Match(..totals, missing: int.min(max_count, totals.missing + 1))
    WriteFailed ->
      Match(..totals, failed: int.min(max_count, totals.failed + 1))
  }
}

fn remove(table: Table, old: Row) -> Bool {
  select_delete(table, [#(old, [], [True])]) == 1
}

fn replace(table: Table, old: Row, marker: Marker) -> Bool {
  select_replace(table, [#(old, [], [Const(#(old.0, marker))])]) == 1
}

type TableOption {
  Public
}

type Const {
  Const(Row)
}

@external(erlang, "erlang", "phash2")
fn phash2(session: String, range: Int) -> Int

@external(erlang, "ets", "new")
fn table(name: Atom, options: List(TableOption)) -> Table

@external(erlang, "ets", "lookup")
fn lookup(table: Table, key: Int) -> List(Row)

@external(erlang, "ets", "insert_new")
fn insert_new(table: Table, row: Row) -> Bool

@external(erlang, "ets", "select_delete")
fn select_delete(table: Table, spec: List(#(Row, List(Nil), List(Bool)))) -> Int

@external(erlang, "ets", "select_replace")
fn select_replace(
  table: Table,
  spec: List(#(Row, List(Nil), List(Const))),
) -> Int

//// The yearly wrapped snapshot and its seen flag (robot-docs/stats.md). A
//// defect here starts a second job while one runs, answers ready with a
//// snapshot made for another clock, counts a face outside the year or in a
//// message the model did not write, offers a year before December or one
//// with too few active days, or lets a second "seen" move the first time.
//// While the backfill still counts older history, a defect computes the
//// snapshot from partial counts, hides a year that has its days, or answers
//// without saying what the job waits on.

import albedo/records/storage/migrations/stats_hours
import albedo/records/usage/stats
import albedo/records/usage/wrapped
import albedo/runtime
import albedo/session/registry
import albedo/support/store_fixture
import albedo_model as types
import albedo_property/poll
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/transcript_codec
import albedo_wire/usage as wire
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

const day_ms = 86_400_000

fn with_ledger(body: fn(store.Store) -> Nil) -> Nil {
  use ledger <- with_history(fn(_) { Nil })
  body(ledger)
}

/// A home whose rows from `history` were written before the upgrade, so they
/// wait for the backfill.
fn with_history(
  history: fn(store.Store) -> Nil,
  body: fn(store.Store) -> Nil,
) -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  history(ledger)
  let assert Ok(Nil) = stats_hours.run(ledger)
  body(ledger)
  runtime.stop(host)
}

/// Midnight of `month`/`day` 2026 in a clock `offset` minutes ahead of UTC.
fn on(month: Int, day: Int, offset: Int) -> Int {
  stats.days_from_civil(2026, month, day) * day_ms - offset * 60_000
}

fn write(ledger: store.Store, sql: String, values: List(sqlight.Value)) -> Nil {
  let assert Ok(Nil) = store_fixture.write(ledger, sql, values)
  Nil
}

fn session(ledger: store.Store, id: String) -> Nil {
  write(
    ledger,
    "INSERT INTO sessions(id,cwd,model,protocol,created_at) VALUES(?,'/w','m','responses',?)",
    [sqlight.text(id), sqlight.int(on(1, 1, 0) - 2 * day_ms)],
  )
}

fn row(ledger: store.Store, id: String, at: Int, input: types.Input) -> Nil {
  let saved = transcript_codec.store(transcript_codec.pack(input))
  write(
    ledger,
    "INSERT INTO transcript(session,payload,raw_bytes,timestamp,row_class) VALUES(?,?,?,?,?)",
    [
      sqlight.text(id),
      sqlight.blob(saved.payload),
      sqlight.nullable(sqlight.int, saved.raw_bytes),
      sqlight.int(at),
      sqlight.text(case input {
        types.User(_) -> "user"
        _ -> "other"
      }),
    ],
  )
}

fn turn(ledger: store.Store, id: String, at: Int) -> Nil {
  write(
    ledger,
    "INSERT INTO input_turns(id,session,state,started_at) VALUES(?,'s','completed',?)",
    [sqlight.text(id), sqlight.int(at)],
  )
}

fn ready(
  ledger: store.Store,
  sources: stats.Contributions,
  now: Int,
  offset: Int,
) -> wire.WrappedState {
  let assert Ok(state) =
    poll.until(10_000, 20, fn() {
      let assert Ok(state) = wrapped.state(ledger, sources, now, 2026, offset)
      case state.status {
        wire.WrappedStateStatusReady -> Ok(state)
        _ -> Error(Nil)
      }
    })
  state
}

pub fn the_snapshot_counts_the_years_assistant_faces_test() -> Nil {
  use ledger <- with_ledger
  let offset = -300
  session(ledger, "s")
  // Long rows are compressed, so the query cannot tell a tool result apart.
  let long = string.repeat("words ", 200)
  row(ledger, "s", on(3, 1, offset), types.Assistant("done (・ω・) and ʕ•ᴥ•ʔ"))
  row(ledger, "s", on(3, 2, offset), types.Assistant(long <> "again ʕ•ᴥ•ʔ"))
  // Not the model's, and not this year's.
  let result = types.ToolOutput("call", long <> "(T_T)", [])
  row(ledger, "s", on(3, 2, offset), result)
  row(ledger, "s", on(3, 3, offset), types.User("me (^_^)"))
  row(ledger, "s", on(1, 1, offset) - 1000, types.Assistant("last year (T_T)"))
  row(ledger, "s", on(1, 1, offset) + 366 * day_ms, types.Assistant("(T_T)"))
  list.each(int_range(20), fn(day) {
    turn(ledger, "t" <> int.to_string(day), on(2, 1, offset) + day * day_ms)
  })
  let facts = [
    #("fake", fn(_, window: extension.StatsWindow) {
      Ok([
        extension.StatsFact(
          "fake.window",
          "window",
          window.until_ms - window.since_ms,
        ),
      ])
    }),
    #("broken", fn(_, _) { Error("no table") }),
  ]
  let sources = stats.Contributions(facts:, tool_names: [])
  let now = on(12, 2, offset)
  let assert Ok(first) = wrapped.state(ledger, sources, now, 2026, offset)
  assert first.status == wire.WrappedStateStatusComputing
  assert first.report == None
  let state = ready(ledger, sources, now, offset)
  assert state.available
  assert state.kaomoji
    == Some(
      wire.WrappedKaomojiTally(total: 3, distinct: 2, top: [
        wire.WrappedKaomoji("ʕ•ᴥ•ʔ", 2),
        wire.WrappedKaomoji("(・ω・)", 1),
      ]),
    )
  let assert Some(report) = state.report
  assert report.year == Some(2026)
  assert report.totals.active_days == 20
  assert report.extension_facts
    == [wire.StatsExtensionFact("fake", "fake.window", "window", 365 * day_ms)]
  // Completed reports saved before the backfill had no progress field.
  write(
    ledger,
    "UPDATE wrapped_snapshots SET report = json_remove(report, '$.progress') WHERE year = 2026",
    [],
  )
  let assert Ok(previous) = wrapped.state(ledger, sources, now, 2026, offset)
  assert previous.status == wire.WrappedStateStatusReady
  assert previous.report == Some(report)
  // Another clock's snapshot is stale: it is recomputed, and the old one is
  // answered meanwhile.
  let assert Ok(other) = wrapped.state(ledger, sources, now, 2026, 0)
  assert other.status == wire.WrappedStateStatusComputing
  assert other.report == Some(report)
  let again = ready(ledger, sources, now, 0)
  let assert Some(again_report) = again.report
  assert again_report.utc_offset_minutes == 0
  // A current timestamp alone cannot make an unreadable snapshot ready.
  write(
    ledger,
    "UPDATE wrapped_snapshots SET kaomoji = '{}' WHERE year = 2026",
    [],
  )
  let assert Ok(repair) = wrapped.state(ledger, sources, now, 2026, 0)
  assert repair.status == wire.WrappedStateStatusComputing
  assert repair.kaomoji == None
  assert ready(ledger, sources, now, 0).kaomoji == again.kaomoji
}

pub fn a_year_is_offered_from_december_with_enough_active_days_test() -> Nil {
  use ledger <- with_ledger
  session(ledger, "s")
  list.each(int_range(13), fn(day) {
    turn(ledger, "t" <> int.to_string(day), on(2, 1, 0) + day * day_ms)
  })
  let assert Ok(few) =
    wrapped.state(ledger, stats.no_contributions, on(12, 5, 0), 2026, 0)
  assert !few.available
  turn(ledger, "t13", on(6, 1, 0))
  let assert Ok(november) =
    wrapped.state(ledger, stats.no_contributions, on(12, 1, 0) - 1, 2026, 0)
  assert !november.available
  let assert Ok(december) =
    wrapped.state(ledger, stats.no_contributions, on(12, 1, 0), 2026, 0)
  assert december.available
}

pub fn seen_keeps_its_first_time_until_cleared_test() -> Nil {
  use ledger <- with_ledger
  let assert Ok(unseen) =
    wrapped.state(ledger, stats.no_contributions, on(12, 5, 0), 2026, 0)
  assert !unseen.seen && unseen.seen_at == None
  let assert Ok(Nil) = wrapped.mark_seen(ledger, on(12, 5, 0), 2026)
  let assert Ok(Nil) = wrapped.mark_seen(ledger, on(12, 9, 0), 2026)
  let assert Ok(seen) =
    wrapped.state(ledger, stats.no_contributions, on(12, 10, 0), 2026, 0)
  assert seen.seen
  assert seen.seen_at == Some("2026-12-05T00:00:00.000Z")
  // Another year is its own.
  let assert Ok(other) =
    wrapped.state(ledger, stats.no_contributions, on(12, 10, 0), 2025, 0)
  assert !other.seen
  let assert Ok(Nil) = wrapped.clear_seen(ledger, 2026)
  let assert Ok(Nil) = wrapped.clear_seen(ledger, 2026)
  let assert Ok(cleared) =
    wrapped.state(ledger, stats.no_contributions, on(12, 10, 0), 2026, 0)
  assert !cleared.seen && cleared.seen_at == None
}

pub fn a_year_waits_for_the_backfill_and_is_offered_meanwhile_test() -> Nil {
  use ledger <- with_history(fn(ledger) {
    session(ledger, "s")
    list.each(int_range(20), fn(day) {
      turn(ledger, "t" <> int.to_string(day), on(2, 1, 0) + day * day_ms)
    })
  })
  let now = on(12, 2, 0)
  // Twenty turns and their session wait.
  let gathering =
    Some(wire.WrappedProgress(wire.WrappedProgressPhaseGathering, 0, 21))
  let assert Ok(first) =
    wrapped.state(ledger, stats.no_contributions, now, 2026, 0)
  assert first.available
  assert first.status == wire.WrappedStateStatusComputing
  assert first.progress == gathering
  let assert Ok(partial) =
    stats.report(ledger, stats.no_contributions, now, Some(2026), 0)
  assert partial.progress == gathering
  // The job does not count from the partial totals.
  let assert Error(Nil) =
    poll.until(300, 20, fn() {
      let assert Ok(state) =
        wrapped.state(ledger, stats.no_contributions, now, 2026, 0)
      case state.status, state.progress == gathering {
        wire.WrappedStateStatusComputing, True -> Error(Nil)
        _, _ -> Ok(Nil)
      }
    })
  gather_all(ledger)
  let state = ready(ledger, stats.no_contributions, now, 0)
  assert state.progress == None
  let assert Some(report) = state.report
  assert report.totals.active_days == 20
  assert report.progress == None
  let assert Ok(whole) =
    stats.report(ledger, stats.no_contributions, now, Some(2026), 0)
  assert whole.progress == None
}

fn gather_all(ledger: store.Store) -> Nil {
  case stats_hours.gather(ledger, fn(_) { 7 }) {
    Ok(Some(_)) -> gather_all(ledger)
    Ok(None) -> Nil
    Error(reason) -> panic as reason
  }
}

fn int_range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

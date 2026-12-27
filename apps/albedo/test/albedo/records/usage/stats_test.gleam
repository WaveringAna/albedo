//// The year a `GET /stats` report covers and the calendar facts it derives
//// from the hourly counts, compared with Erlang's calendar. Catches a year or
//// day that begins at UTC midnight instead of the client's, an hour from the
//// next year counted, a weekday off by one, a streak broken or joined across a
//// gap, and a busiest day picked by the wrong count.

import albedo/records/usage/stats
import albedo/runtime
import albedo/session/registry
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/store
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import qcheck
import sqlight

const hour_ms = 3_600_000

type Row {
  Row(hour: Int, kind: String, count: Int)
}

type Case {
  Case(year: Int, offset_minutes: Int, rows: List(Row))
}

@external(erlang, "calendar", "gregorian_days_to_date")
fn gregorian_days_to_date(days: Int) -> #(Int, Int, Int)

@external(erlang, "calendar", "date_to_gregorian_days")
fn date_to_gregorian_days(year: Int, month: Int, day: Int) -> Int

@external(erlang, "calendar", "day_of_the_week")
fn day_of_the_week(year: Int, month: Int, day: Int) -> Int

/// Days from year 0 to 1970-01-01 in Erlang's calendar.
const epoch_days = 719_528

pub fn civil_dates_match_erlangs_calendar_test() -> Nil {
  use day <- albedo_property.run(500, qcheck.bounded_int(-700_000, 3_000_000))
  let date = gregorian_days_to_date(day + epoch_days)
  assert stats.civil_from_days(day) == date
  assert stats.days_from_civil(date.0, date.1, date.2) == day
}

fn case_generator() -> qcheck.Generator(Case) {
  use year <- qcheck.bind(qcheck.bounded_int(2024, 2027))
  use offset_minutes <- qcheck.bind(
    qcheck.from_generators(qcheck.return(0), [
      qcheck.return(-300),
      qcheck.return(330),
      qcheck.return(840),
      qcheck.return(-720),
      qcheck.bounded_int(-12, 14) |> qcheck.map(fn(hours) { hours * 60 }),
    ]),
  )
  // Hours from two days before the year to two days into the next one, and
  // a few within it.
  let start = date_to_gregorian_days(year, 1, 1) - epoch_days
  let close =
    qcheck.from_generators(qcheck.bounded_int(-48, 48), [
      qcheck.bounded_int(365 * 24 - 48, 367 * 24 + 48),
      qcheck.bounded_int(0, 30 * 24),
    ])
  let row = {
    use hour <- qcheck.bind(close)
    use kind <- qcheck.bind(
      qcheck.from_generators(qcheck.return("turn"), [qcheck.return("typed")]),
    )
    use count <- qcheck.map(qcheck.bounded_int(1, 5))
    Row(start * 24 + hour, kind, count)
  }
  use rows <- qcheck.map(qcheck.generic_list(row, qcheck.bounded_int(0, 40)))
  Case(year, offset_minutes, rows)
}

/// The client's date and hour of an hour's start.
fn local(row: Row, offset_minutes: Int) -> #(#(Int, Int, Int), Int) {
  let minutes = row.hour * 60 + offset_minutes
  let days = int.floor_divide(minutes, 1440) |> unwrap
  let date = gregorian_days_to_date(days + epoch_days)
  #(date, { minutes - days * 1440 } / 60)
}

fn unwrap(value: Result(Int, Nil)) -> Int {
  let assert Ok(value) = value
  value
}

fn date_text(date: #(Int, Int, Int)) -> String {
  stats.date(stats.days_from_civil(date.0, date.1, date.2))
}

pub fn a_years_days_follow_the_clients_calendar_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  {
    use case_ <- albedo_property.run(50, case_generator())
    check(ledger, case_)
  }
  runtime.stop(host)
}

fn check(ledger: store.Store, case_: Case) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DELETE FROM stats_hours", [])
  list.each(case_.rows, fn(row) {
    let assert Ok(Nil) =
      store_fixture.write(
        ledger,
        "INSERT INTO stats_hours(hour_ms,kind,name,count) VALUES(?,?,'',?) ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
        [
          sqlight.int(row.hour * hour_ms),
          sqlight.text(row.kind),
          sqlight.int(row.count),
        ],
      )
  })
  let in_year =
    list.filter_map(case_.rows, fn(row) {
      let #(date, hour) = local(row, case_.offset_minutes)
      case date.0 == case_.year {
        True -> Ok(#(date, hour, row))
        False -> Error(Nil)
      }
    })
  // Per day: turns and typed messages.
  let days =
    list.fold(in_year, dict.new(), fn(days, entry) {
      let #(date, _, row) = entry
      dict.upsert(days, date, fn(total) {
        let #(turns, typed) = option.unwrap(total, #(0, 0))
        case row.kind {
          "turn" -> #(turns + row.count, typed)
          _ -> #(turns, typed + row.count)
        }
      })
    })
    |> dict.to_list
    |> list.sort(fn(a, b) { compare_dates(a.0, b.0) })
  let active =
    list.filter_map(days, fn(day) {
      case day.1.0 > 0 {
        True -> Ok(date_to_gregorian_days(day.0.0, day.0.1, day.0.2))
        False -> Error(Nil)
      }
    })
  let assert Ok(report) =
    stats.report(
      ledger,
      stats.no_contributions,
      0,
      Some(case_.year),
      case_.offset_minutes,
    )
  assert list.map(report.days, fn(day) {
      #(day.date, day.turns, day.typed_messages)
    })
    == list.map(days, fn(day) { #(date_text(day.0), day.1.0, day.1.1) })
  assert report.totals.active_days == list.length(active)
  assert report.totals.longest_streak_days == longest_run(active)
  let busiest =
    list.filter(days, fn(day) { day.1.0 > 0 })
    |> list.sort(fn(a, b) {
      int.compare(b.1.0, a.1.0)
      |> order.break_tie(compare_dates(a.0, b.0))
    })
    |> list.first
  assert option.map(report.busiest_day, fn(day) { day.date })
    == case busiest {
      Ok(day) -> Some(date_text(day.0))
      Error(Nil) -> None
    }
  // Typed messages by weekday (Monday first) and hour.
  let typed = list.filter(in_year, fn(entry) { { entry.2 }.kind == "typed" })
  let slot = fn(weekday, hour) {
    list.fold(typed, 0, fn(sum, entry) {
      let #(date, at, row) = entry
      case
        day_of_the_week(date.0, date.1, date.2) - 1 == weekday && at == hour
      {
        True -> sum + row.count
        False -> sum
      }
    })
  }
  assert report.punchcard
    == list.map(range(7), fn(weekday) {
      list.map(range(24), fn(hour) { slot(weekday, hour) })
    })
  assert report.hours
    == list.map(range(24), fn(hour) {
      list.fold(range(7), 0, fn(sum, weekday) { sum + slot(weekday, hour) })
    })
}

/// The longest run of consecutive days in `days`, which is sorted.
fn longest_run(days: List(Int)) -> Int {
  list.fold(days, #(0, 0, -10), fn(state, day) {
    let #(best, run, last) = state
    let run = case day == last + 1 {
      True -> run + 1
      False -> 1
    }
    #(int.max(best, run), run, day)
  }).0
}

fn compare_dates(a: #(Int, Int, Int), b: #(Int, Int, Int)) -> order.Order {
  int.compare(a.0, b.0)
  |> order.break_tie(int.compare(a.1, b.1))
  |> order.break_tie(int.compare(a.2, b.2))
}

fn range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

/// Recorded names an extension renames count together under the new name;
/// a namer that fails renames nothing.
pub fn tools_are_reported_by_the_names_extensions_give_them_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let hour = { date_to_gregorian_days(2026, 3, 1) - epoch_days } * 24 * hour_ms
  list.each(
    [
      #("python", 5),
      #("mcp_w_s_0123456789", 2),
      #("mcp_w_s_abcdef0123", 4),
      #("other", 1),
    ],
    fn(row) {
      let assert Ok(Nil) =
        store_fixture.write(
          ledger,
          "INSERT INTO stats_hours(hour_ms,kind,name,count) VALUES(?,'tool',?,?)",
          [sqlight.int(hour), sqlight.text(row.0), sqlight.int(row.1)],
        )
    },
  )
  let namers = [
    #("mcp", fn(_, recorded: List(String)) {
      Ok(
        list.filter_map(recorded, fn(name) {
          case name {
            "mcp_w_s_" <> _ -> Ok(#(name, "w/s"))
            _ -> Error(Nil)
          }
        }),
      )
    }),
    #("broken", fn(_, _) { Error("no table") }),
  ]
  let assert Ok(report) =
    stats.report(
      ledger,
      stats.Contributions(facts: [], tool_names: namers),
      0,
      Some(2026),
      0,
    )
  assert list.map(report.tools, fn(tool) { #(tool.name, tool.calls) })
    == [#("w/s", 6), #("python", 5), #("other", 1)]
  assert report.totals.tool_calls == 12
  runtime.stop(host)
}

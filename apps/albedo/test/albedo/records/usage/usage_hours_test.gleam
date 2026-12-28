//// What `GET /usage` counts, compared with a model that recomputes the whole
//// summary from the hourly rows. Catches a day that begins at UTC midnight
//// instead of the client's, an hour stamped after today counted in a list the
//// days cannot show, scopes that follow the filter instead of the window, an
//// account matched without its provider, a list cut without saying so, and
//// day totals taken from the lines shown rather than from every hour.
//// Everything here is the query over `usage_hours`, so no daemon is needed.

import albedo/generated/sql/records/usage/usage_hours_sql
import albedo/records/usage/usage_hours.{type Filter, AllScopes, OfProvider}
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_clock
import albedo_property
import albedo_sdk/store
import albedo_wire/usage as wire
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import gleeunit/should
import qcheck
import sqlight

const day_ms = 86_400_000

const hour_ms = 3_600_000

/// One hour of one profile, provider, account, model and kind.
type Row {
  Row(
    hour: Int,
    profile: String,
    provider: String,
    account: String,
    model: String,
    kind: String,
    calls: Int,
    input: Int,
    output: Int,
  )
}

type Case {
  Case(
    now_ms: Int,
    days: Int,
    offset_minutes: Int,
    rows: List(Row),
    filter: Filter,
  )
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

/// Rows over a small key domain, so the same line repeats across hours and
/// kinds and an `INSERT OR REPLACE` overwrites an earlier one, stamped from
/// five days back to two days ahead of now.
fn row_generator(now_hour: Int) -> qcheck.Generator(Row) {
  use hour <- qcheck.bind(qcheck.bounded_int(-24 * 5, 48))
  use profile <- qcheck.bind(pick(["p", "q"]))
  use provider <- qcheck.bind(pick(["a", "b", "c"]))
  use account <- qcheck.bind(pick(["", "x", "y"]))
  use model <- qcheck.bind(pick(["m1", "m2", "m3"]))
  use kind <- qcheck.bind(pick(["turn", "title"]))
  use calls <- qcheck.bind(qcheck.bounded_int(0, 3))
  use input <- qcheck.bind(qcheck.bounded_int(0, 50))
  use output <- qcheck.map(qcheck.bounded_int(0, 20))
  Row(
    now_hour + hour * hour_ms,
    profile,
    provider,
    account,
    model,
    kind,
    calls,
    input,
    output,
  )
}

fn filter_generator() -> qcheck.Generator(Filter) {
  qcheck.from_generators(qcheck.return(AllScopes), [
    {
      // `d` has no rows, and `z` is an account no provider has.
      use provider <- qcheck.bind(pick(["a", "b", "d"]))
      use account <- qcheck.map(qcheck.option_from(pick(["", "x", "z"])))
      OfProvider(provider, account)
    },
  ])
}

/// Offsets every zone uses, half and quarter hours included, at both ends of
/// the range the route accepts.
fn offset_generator() -> qcheck.Generator(Int) {
  qcheck.from_generators(pick([-720, -570, -480, -30, 0, 30, 330, 345, 840]), [
    qcheck.bounded_int(-720, 840),
  ])
}

fn case_generator(
  extra: fn(Int) -> qcheck.Generator(List(Row)),
) -> qcheck.Generator(Case) {
  use now_ms <- qcheck.bind(qcheck.bounded_int(
    1_700_000_000_000,
    1_700_000_000_000 + 3 * day_ms,
  ))
  let now_hour = now_ms / hour_ms * hour_ms
  use days <- qcheck.bind(qcheck.bounded_int(1, 4))
  use offset_minutes <- qcheck.bind(offset_generator())
  use rows <- qcheck.bind(qcheck.generic_list(
    row_generator(now_hour),
    qcheck.bounded_int(0, 30),
  ))
  use more <- qcheck.bind(extra(now_hour))
  use filter <- qcheck.map(filter_generator())
  Case(now_ms, days, offset_minutes, list.append(rows, more), filter)
}

/// Enough lines or scopes within today to reach either cut, on either side
/// of it.
fn wide_rows(now_hour: Int) -> qcheck.Generator(List(Row)) {
  use lines <- qcheck.bind(qcheck.bounded_int(95, 105))
  use scopes <- qcheck.map(qcheck.bounded_int(195, 205))
  let line_rows =
    list.map(int_range(lines), fn(index) {
      Row(now_hour, "p", "a", "", "wide" <> pad(index), "turn", 1, index % 7, 1)
    })
  let scope_rows =
    list.map(int_range(scopes), fn(index) {
      Row(now_hour, "p", "s" <> pad(index), "", "one", "turn", 1, 1, 0)
    })
  list.append(line_rows, scope_rows)
}

fn int_range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

fn pad(index: Int) -> String {
  string.pad_start(int.to_string(index), 3, "0")
}

// The model -------------------------------------------------------------------

fn filtered(filter: Filter, row: Row) -> Bool {
  case filter {
    AllScopes -> True
    OfProvider(provider, None) -> row.provider == provider
    OfProvider(provider, Some(account)) ->
      row.provider == provider && row.account == account
  }
}

/// The calls, input and output of `rows`, the counts a row has.
fn used(rows: List(Row)) -> #(Int, Int, Int) {
  list.fold(rows, #(0, 0, 0), fn(total, row) {
    #(total.0 + row.calls, total.1 + row.input, total.2 + row.output)
  })
}

/// A provider without an account pool has no account.
fn account(row: Row) -> Option(String) {
  case row.account {
    "" -> None
    account -> Some(account)
  }
}

/// The summary recomputed from the rows: the client's day of `now`, the days
/// before it, every hour inside them, the filter on the days and lines, and the
/// scopes from the whole window.
fn model(case_: Case) -> wire.UsageSummary {
  let Case(now_ms, days, offset_minutes, rows, filter) = case_
  let offset_ms = offset_minutes * 60_000
  let day_of = fn(ms) { int.floor_divide(ms + offset_ms, day_ms) |> unwrap }
  let today = day_of(now_ms)
  let first = today - days + 1
  // The row a key keeps is the last one written.
  let stored =
    list.fold(rows, dict.new(), fn(stored, row) {
      dict.insert(
        stored,
        #(row.hour, row.profile, row.provider, row.account, row.model, row.kind),
        row,
      )
    })
    |> dict.values
  let window =
    list.filter(stored, fn(row) {
      let day = day_of(row.hour)
      day >= first && day <= today
    })
  let counted = list.filter(window, filtered(filter, _))
  let day_list =
    list.map(int_range(days), fn(index) {
      let day = first + index
      let #(calls, input_tokens, output_tokens) =
        used(list.filter(counted, fn(row) { day_of(row.hour) == day }))
      wire.UsageDay(
        start: albedo_clock.format_rfc3339(day * day_ms - offset_ms),
        calls:,
        errors: 0,
        input_tokens:,
        cached_input_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens:,
        reasoning_tokens: 0,
      )
    })
  let lines =
    list.group(counted, fn(row) {
      #(row.profile, row.provider, account(row), row.model)
    })
    |> dict.to_list
    |> list.map(fn(entry) {
      let #(#(profile, provider, account, model), rows) = entry
      let #(calls, input_tokens, output_tokens) = used(rows)
      wire.UsageLine(
        profile:,
        provider:,
        account:,
        model:,
        calls:,
        errors: 0,
        input_tokens:,
        cached_input_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens:,
        reasoning_tokens: 0,
      )
    })
    |> list.sort(by_use)
  let scopes =
    window
    |> list.map(fn(row) { wire.UsageScope(row.provider, account(row)) })
    |> list.unique
    |> list.sort(by_scope)
  wire.UsageSummary(
    generated_at: albedo_clock.format_rfc3339(now_ms),
    utc_offset_minutes: offset_minutes,
    days: day_list,
    lines: list.take(lines, 100),
    scopes: list.take(scopes, 200),
    lines_truncated: list.length(lines) > 100,
    scopes_truncated: list.length(scopes) > 200,
  )
}

fn unwrap(result: Result(Int, Nil)) -> Int {
  let assert Ok(value) = result
  value
}

fn by_use(a: wire.UsageLine, b: wire.UsageLine) -> order.Order {
  let used = fn(line: wire.UsageLine) { line.input_tokens + line.output_tokens }
  int.compare(used(b), used(a))
  |> order.break_tie(string.compare(a.profile, b.profile))
  |> order.break_tie(string.compare(a.provider, b.provider))
  |> order.break_tie(by_account(a.account, b.account))
  |> order.break_tie(string.compare(a.model, b.model))
}

/// No account sorts first, as the empty one the rows store does.
fn by_account(a: Option(String), b: Option(String)) -> order.Order {
  string.compare(option.unwrap(a, ""), option.unwrap(b, ""))
}

fn by_scope(a: wire.UsageScope, b: wire.UsageScope) -> order.Order {
  string.compare(a.provider, b.provider)
  |> order.break_tie(by_account(a.account, b.account))
}

// The property ----------------------------------------------------------------

fn seed(ledger: store.Store, rows: List(Row)) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DELETE FROM usage_hours", [])
  list.each(rows, fn(row) {
    let assert Ok(Nil) =
      store_fixture.write(
        ledger,
        "INSERT OR REPLACE INTO usage_hours(hour_ms,profile,provider,account,model,kind,calls,errors,input_tokens,cached_input_tokens,cache_creation_tokens,output_tokens,reasoning_tokens) VALUES(?,?,?,?,?,?,?,0,?,0,0,?,0)",
        [
          sqlight.int(row.hour),
          sqlight.text(row.profile),
          sqlight.text(row.provider),
          sqlight.text(row.account),
          sqlight.text(row.model),
          sqlight.text(row.kind),
          sqlight.int(row.calls),
          sqlight.int(row.input),
          sqlight.int(row.output),
        ],
      )
  })
}

fn ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = store.writing(ledger, usage_hours_sql.create_usage_hours)
  ledger
}

fn check(ledger: store.Store, case_: Case) -> Nil {
  seed(ledger, case_.rows)
  usage_hours.summary(
    ledger,
    case_.now_ms,
    case_.days,
    case_.offset_minutes,
    case_.filter,
  )
  |> should.equal(Ok(model(case_)))
}

pub fn a_summary_counts_what_the_hours_in_its_window_hold_test() -> Nil {
  let ledger = ledger()
  use case_ <- albedo_property.run(
    150,
    case_generator(fn(_) { qcheck.return([]) }),
  )
  check(ledger, case_)
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn the_lines_and_scopes_are_cut_and_say_so_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let ledger = ledger()
  use case_ <- albedo_property.run(25, case_generator(wide_rows))
  check(ledger, case_)
}

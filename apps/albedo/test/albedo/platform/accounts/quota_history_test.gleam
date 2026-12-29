//// Reading quota samples back (quota.md "Reading them back"), against a
//// linear scan of what was recorded. The defects: history out of newest-first
//// order, a page that skips or repeats a row, a filter or `since` that keeps
//// another limit's or an older row, the latest reading not the newest one,
//// and a failure kept as the latest after the account answered again. The
//// filter a request names is parsed by `filter_from`, whose refusals are
//// checked too.

import albedo/platform/accounts/quota
import albedo/runtime
import albedo/support/store_fixture
import albedo_clock
import albedo_property
import albedo_sdk/store
import albedo_sdk/usage_feed
import albedo_wire/usage as wire
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import qcheck.{type Generator}

type Report {
  Report(
    provider: String,
    account: String,
    /// The limits it carried; none records one failure row.
    limits: List(String),
    observed_at: Int,
  )
}

/// One recorded row, as the scan sees it.
type Row {
  Row(provider: String, account: String, limit: String, observed_at: Int)
}

pub fn history_and_latest_match_a_scan_of_what_was_recorded_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(reports, filter, page) <- albedo_property.run(
    100,
    qcheck.tuple3(reports(), filter(), qcheck.bounded_int(1, 4)),
  )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let database = runtime.ledger(host)
  let assert Ok(_) = quota.initialise(database)
  list.each(reports, fn(report) {
    quota.record(
      database,
      usage_feed.Target(report.provider, report.account, json.null()),
      None,
      list.map(report.limits, fn(id) {
        usage_feed.Limit(id, id, Some(50.0), None, None, None, None, "ok", None)
      }),
      case report.limits {
        [] -> Some("no quota")
        _ -> None
      },
      report.observed_at,
    )
  })
  let rows =
    list.flat_map(reports, fn(report) {
      case report.limits {
        [] -> [Row(report.provider, report.account, "", report.observed_at)]
        limits ->
          list.map(limits, fn(id) {
            Row(report.provider, report.account, id, report.observed_at)
          })
      }
    })
  // Newest first, then paged by the last id each page returned.
  let expected = list.reverse(rows) |> list.filter(matches(_, filter))
  let paged = pages(database, filter, page, 0, [], list.length(rows) + 1)
  assert list.map(paged, row_of) == expected
  assert list.all(list.window_by_2(paged), fn(pair) {
    pair.0.sequence > pair.1.sequence
  })
  let assert Ok(latest) = quota.latest(database)
  assert list.sort(list.map(latest, row_of), compare_rows)
    == list.sort(latest_of(rows), compare_rows)
  runtime.stop(host)
}

pub fn a_failed_limit_rolls_back_the_whole_poll_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let database = runtime.ledger(host)
  let assert Ok(_) = quota.initialise(database)
  let assert Ok(_) =
    store_fixture.write(
      database,
      "CREATE TRIGGER reject_limit BEFORE INSERT ON quota_sample
     WHEN NEW.limit_id = 'second' BEGIN SELECT RAISE(ABORT, 'failed limit'); END",
      [],
    )
  let limits =
    list.map(["first", "second"], fn(id) {
      usage_feed.Limit(id, id, Some(50.0), None, None, None, None, "ok", None)
    })
  quota.record(
    database,
    usage_feed.Target("provider", "account", json.null()),
    None,
    limits,
    None,
    1000,
  )
  let rows = quota.history(database, quota.Everything, 0, 10)
  runtime.stop(host)
  assert rows == Ok([])
}

pub fn a_history_filter_names_all_three_or_none_test() -> Nil {
  let trail = [
    #("quota_provider", "p"),
    #("quota_account", "a"),
    #("quota_limit", "x"),
  ]
  assert quota.filter_from([]) == Ok(quota.Everything)
  assert quota.filter_from(trail) == Ok(quota.Trail("p", "a", "x", None))
  let assert Ok(quota.Trail("p", "a", "x", Some(_))) =
    quota.filter_from([#("quota_since", "2026-01-01T00:00:00Z"), ..trail])
  let assert Error(_) =
    quota.filter_from([#("quota_since", "not-a-timestamp"), ..trail])
  let assert Error(_) = quota.filter_from([#("quota_account", "a")])
  let assert Error(_) =
    quota.filter_from([#("quota_since", "2026-01-01T00:00:00Z")])
  Nil
}

fn pages(
  database: store.Store,
  filter: quota.Filter,
  size: Int,
  before: Int,
  seen: List(wire.QuotaObservation),
  left: Int,
) -> List(wire.QuotaObservation) {
  assert left > 0 as "paging never ended"
  let assert Ok(page) = quota.history(database, filter, before, size)
  assert list.length(page) <= size
  case list.last(page) {
    Error(Nil) -> seen
    Ok(last) ->
      pages(
        database,
        filter,
        size,
        last.sequence,
        list.append(seen, page),
        left - 1,
      )
  }
}

fn matches(row: Row, filter: quota.Filter) -> Bool {
  case filter {
    quota.Everything -> True
    quota.Trail(provider, account, limit, since) ->
      row.provider == provider
      && row.account == account
      && row.limit == limit
      && case since {
        None -> True
        Some(since) -> row.observed_at >= since
      }
  }
}

/// The newest row of each account, provider and limit, except a failure row
/// when a later row of a real limit shows the account answered.
fn latest_of(rows: List(Row)) -> List(Row) {
  let indexed = list.index_map(rows, fn(row, index) { #(index, row) })
  list.filter_map(indexed, fn(entry) {
    let #(index, row) = entry
    let newer =
      list.filter(indexed, fn(other) {
        other.0 > index
        && { other.1 }.provider == row.provider
        && { other.1 }.account == row.account
      })
    let superseded =
      list.any(newer, fn(other) { { other.1 }.limit == row.limit })
    let answered =
      row.limit == "" && list.any(newer, fn(other) { { other.1 }.limit != "" })
    case superseded || answered {
      True -> Error(Nil)
      False -> Ok(row)
    }
  })
}

fn row_of(sample: wire.QuotaObservation) -> Row {
  let assert Ok(observed_at) = albedo_clock.parse_rfc3339(sample.observed_at)
  Row(sample.provider, sample.account_id, sample.limit_id, observed_at)
}

fn compare_rows(a: Row, b: Row) -> order.Order {
  let key = fn(row: Row) {
    row.provider <> "/" <> row.account <> "/" <> row.limit
  }
  string.compare(key(a), key(b))
}

fn reports() -> Generator(List(Report)) {
  qcheck.generic_list(
    qcheck.map4(
      one_of(["p", "q"]),
      one_of(["a", "b"]),
      qcheck.from_generators(qcheck.return([]), [
        qcheck.return(["x"]),
        qcheck.return(["x", "y"]),
        qcheck.return(["y"]),
      ]),
      qcheck.bounded_int(0, 5),
      fn(provider, account, limits, step) {
        Report(provider, account, limits, 1_000_000 + step * 1000)
      },
    ),
    qcheck.bounded_int(0, 12),
  )
}

fn filter() -> Generator(quota.Filter) {
  qcheck.from_generators(qcheck.return(quota.Everything), [
    qcheck.map4(
      one_of(["p", "q"]),
      one_of(["a", "b"]),
      one_of(["x", "y", ""]),
      qcheck.option_from(qcheck.bounded_int(0, 5)),
      fn(provider, account, limit, since) {
        quota.Trail(
          provider,
          account,
          limit,
          option.map(since, fn(step) { 1_000_000 + step * 1000 }),
        )
      },
    ),
  ])
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

pub fn used_text_round_trips_through_record_and_reads_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let database = runtime.ledger(host)
  let assert Ok(_) = quota.initialise(database)
  quota.record(
    database,
    usage_feed.Target("github-copilot", "karitham", json.null()),
    Some("business"),
    [
      usage_feed.Limit(
        "premium_interactions",
        "Premium interactions",
        None,
        None,
        None,
        Some(1_798_761_600_000),
        None,
        "ok",
        Some("26843 credits used"),
      ),
    ],
    None,
    1_700_000_000_000,
  )
  let assert Ok(latest) = quota.latest(database)
  let assert Ok(rows) = quota.history(database, quota.Everything, 0, 10)
  runtime.stop(host)
  assert list.map(latest, fn(row) { row.used_text })
    == [Some("26843 credits used")]
  assert list.map(rows, fn(row) { row.used_text })
    == [Some("26843 credits used")]
  assert list.map(latest, fn(row) { row.used_percent }) == [None]
}

pub fn initialise_upgrades_a_table_without_used_text_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let database = runtime.ledger(host)
  let assert Ok(_) =
    store_fixture.write(
      database,
      "CREATE TABLE quota_sample (
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         account TEXT NOT NULL,
         provider TEXT NOT NULL,
         plan TEXT,
         limit_id TEXT NOT NULL DEFAULT '',
         label TEXT NOT NULL DEFAULT '',
         used_percent REAL,
         window_label TEXT,
         window_seconds INTEGER,
         resets_at INTEGER,
         scope TEXT,
         status TEXT NOT NULL DEFAULT '',
         error TEXT,
         observed_at INTEGER NOT NULL,
         source TEXT NOT NULL DEFAULT 'poll'
       );",
      [],
    )
  let assert Ok(_) =
    store_fixture.write(
      database,
      "INSERT INTO quota_sample(account, provider, limit_id, label, status, observed_at)
       VALUES ('legacy', 'github-copilot', 'premium_interactions', 'Premium interactions', 'ok', 1700000000000);",
      [],
    )
  let assert Ok(_) = quota.initialise(database)
  let assert Ok(latest) = quota.latest(database)
  quota.record(
    database,
    usage_feed.Target("github-copilot", "legacy", json.null()),
    None,
    [
      usage_feed.Limit(
        "premium_interactions",
        "Premium interactions",
        None,
        None,
        None,
        None,
        None,
        "ok",
        Some("3 credits used"),
      ),
    ],
    None,
    1_700_000_100_000,
  )
  let assert Ok(after) = quota.latest(database)
  runtime.stop(host)
  // The legacy row predates used_text and reads back without one; the
  // row recorded after the upgrade carries its text.
  let legacy_texts =
    list.filter(latest, fn(row) { row.limit_id == "premium_interactions" })
    |> list.map(fn(row) { row.used_text })
  let fresh_texts =
    list.filter(after, fn(row) { row.limit_id == "premium_interactions" })
    |> list.map(fn(row) { row.used_text })
  assert legacy_texts == [None]
  assert fresh_texts == [Some("3 credits used")]
}

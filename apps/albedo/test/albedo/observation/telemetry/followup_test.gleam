//// Exercise the actual ETS transitions without installing global metrics.
//// A duplicate match or a lost request would skew follow-up attribution.

import albedo/telemetry/followup.{
  Agents, Contended, Discord, Displaced, Expired, Match, Missing, Reported,
  WriteFailed,
}
import albedo_process/parallel
import albedo_property
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

const limit = 9_223_372_036_854_775_807

pub fn only_requests_inside_the_window_reach_the_next_call_test() -> Nil {
  let table = followup.new()
  let negative = Reported(-1, 3)
  let oversized = Reported(3, limit + 1)
  let requests =
    albedo_property.sequence(
      [
        #(
          3,
          qcheck.map(qcheck.bounded_int(0, 1000), fn(n) { Reported(n, 2 * n) }),
        ),
        #(1, qcheck.constant(Reported(0, 0))),
        #(1, qcheck.constant(Reported(limit, 1))),
        #(1, qcheck.constant(Reported(1, limit))),
        #(1, qcheck.constant(negative)),
        #(1, qcheck.constant(oversized)),
        #(2, qcheck.constant(Missing)),
        #(2, qcheck.constant(WriteFailed)),
      ],
      0,
      24,
    )
  use history <- albedo_property.run(48, requests)
  assert followup.record(table, "s", Reported(11, 12), -2) == None
  assert followup.take(table, "s", -1) == Ok(None)
  assert followup.arm(table, "s", Discord, 17, 0) == None
  list.each(history, fn(usage) {
    assert followup.record(table, "s", usage, 100) == None
  })
  let reports =
    list.filter_map(history, fn(request) {
      case request {
        _ if request == negative || request == oversized -> Error(Nil)
        Reported(input, output) -> Ok(#(input, output))
        _ -> Error(Nil)
      }
    })
  let failed = list.count(history, fn(request) { request == WriteFailed })
  let expected =
    Match(
      Discord,
      17,
      list.length(reports),
      list.length(history) - list.length(reports) - failed,
      failed,
      int.min(limit, int.sum(list.map(reports, fn(pair) { pair.0 }))),
      int.min(limit, int.sum(list.map(reports, fn(pair) { pair.1 }))),
    )
  assert followup.take(table, "s", 299_999) == Ok(Some(expected))
  assert followup.take(table, "s", 299_999) == Ok(None)
}

pub fn five_minutes_expires_once_even_after_usage_and_rearming_starts_fresh_test() -> Nil {
  let table = followup.new()
  assert followup.arm(table, "s", Discord, 1, -300_000) == None
  assert followup.record(table, "s", Missing, -1) == None
  assert followup.take(table, "s", 0) == Error(Expired)
  assert followup.take(table, "s", 0) == Ok(None)
  assert followup.arm(table, "s", Discord, 2, 0) == None
  assert followup.record(table, "s", Missing, 300_000) == Some(Expired)
  assert followup.arm(table, "s", Discord, 3, 300_000) == None
  assert followup.arm(table, "s", Discord, 4, 600_000) == Some(Expired)
  assert followup.record(table, "s", WriteFailed, 600_001) == None
  assert followup.arm(table, "s", Agents, 5, 600_002) == Some(Displaced)
  assert followup.take(table, "s", 600_002)
    == Ok(Some(Match(Agents, 5, 0, 0, 0, 0, 0)))
}

pub fn colliding_session_ids_never_share_a_marker_test() -> Nil {
  // These two IDs occupy the same phash2 slot out of 1024.
  let table = followup.new()
  assert followup.arm(table, "alpha", Discord, 1, 0) == None
  assert followup.take(table, "449", 1) == Ok(None)
  assert followup.arm(table, "449", Agents, 2, 2) == Some(Displaced)
  assert followup.record(table, "alpha", Missing, 3) == None
  assert followup.take(table, "alpha", 4) == Ok(None)
  assert followup.take(table, "449", 5)
    == Ok(Some(Match(Agents, 2, 0, 0, 0, 0, 0)))
  let prefix = string.repeat("x", 256)
  assert followup.arm(table, prefix <> "!", Agents, 3, 6) == Some(Displaced)
  assert followup.take(table, prefix, 7) == Ok(None)
}

pub fn concurrent_requests_are_counted_once_or_report_contention_test() -> Nil {
  let table = followup.new()
  use size <- albedo_property.run(8, qcheck.bounded_int(20, 64))
  assert followup.arm(table, "s", Discord, 1, 0) == None
  let workers = list.repeat(Nil, 4)
  let writes =
    parallel.map(workers, 4, fn(_) {
      let writes =
        list.map(list.repeat(Nil, size), fn(_) {
          followup.record(table, "s", Reported(3, 1), 1)
        })
      assert list.all(writes, fn(write) {
        write == None || write == Some(Contended)
      })
      Ok(list.count(writes, fn(write) { write == None }))
    })
  let assert [Ok(a), Ok(b), Ok(c), Ok(d)] = writes
  let count = a + b + c + d
  assert count > 0
  let reads =
    parallel.map(workers, 4, fn(_) { Ok(followup.take(table, "s", 2)) })
  let expected = Match(Discord, 1, count, 0, 0, 3 * count, count)
  assert list.count(reads, fn(read) { read == Ok(Ok(Some(expected))) }) == 1
  assert list.count(reads, fn(read) { read == Ok(Ok(None)) }) == 3
}

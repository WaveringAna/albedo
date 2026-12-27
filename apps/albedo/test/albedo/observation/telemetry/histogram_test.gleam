//// Catch misclassified durations and torn cumulative samples at the atomic
//// owner. A pure model cannot exercise writes racing with a scrape.

import albedo/telemetry/histogram
import albedo_process/parallel
import albedo_property
import gleam/float
import gleam/int
import gleam/list
import gleam/string
import qcheck

pub fn cumulative_buckets_match_inclusive_microsecond_cutoffs_test() -> Nil {
  let durations =
    albedo_property.sequence(
      [
        #(1, qcheck.bounded_int(-1, 1)),
        #(1, qcheck.bounded_int(49_999, 50_001)),
        #(1, qcheck.bounded_int(2_499_999, 2_500_001)),
      ],
      0,
      32,
    )
  use samples <- albedo_property.run(64, durations)
  let hist = histogram.new([50, 2500])
  list.each(samples, histogram.observe(hist, _))
  let assert [
    "t_bucket{api_protocol=\"responses\",le=\"0.05\"} " <> low,
    "t_bucket{api_protocol=\"responses\",le=\"2.5\"} " <> high,
    "t_bucket{api_protocol=\"responses\",le=\"+Inf\"} " <> infinity,
    "t_count{api_protocol=\"responses\"} " <> count,
    "t_sum{api_protocol=\"responses\"} " <> sum,
    "",
  ] =
    histogram.render(hist, "t", "api_protocol=\"responses\"")
    |> string.split("\n")
  let valid = list.filter(samples, fn(us) { us >= 0 })
  assert int.parse(low) == Ok(list.count(valid, fn(us) { us <= 50_000 }))
  assert int.parse(high) == Ok(list.count(valid, fn(us) { us <= 2_500_000 }))
  assert int.parse(infinity) == Ok(list.length(valid))
  assert count == infinity
  let assert Ok(seconds) = float.parse(sum)
  assert float.round(seconds *. 1_000_000.0) == int.sum(valid)
}

pub fn concurrent_scrapes_count_every_sample_in_the_first_bucket_once_test() -> Nil {
  use size <- albedo_property.run(8, qcheck.bounded_int(100, 500))
  let hist = histogram.new([1, 5])
  let batch = list.repeat(1000, size)
  let rounds = list.repeat(Nil, 8)
  let workers = list.repeat(Nil, 4)
  let results =
    parallel.map(workers, 4, fn(_) {
      list.each(rounds, fn(_) {
        list.each(batch, histogram.observe(hist, _))
        let _count = consistent_count(hist)
        Nil
      })
      Ok(Nil)
    })
  assert results == list.repeat(Ok(Nil), 4)
  assert consistent_count(hist) == 4 * 8 * size
}

// Even during writes, when all observations fit in the first bucket every
// cumulative value in the same scrape must agree, not just +Inf and count.
fn consistent_count(hist: histogram.Histogram) -> Int {
  let assert [
    "t_bucket{le=\"0.001\"} " <> first,
    "t_bucket{le=\"0.005\"} " <> second,
    "t_bucket{le=\"+Inf\"} " <> infinity,
    "t_count " <> count,
    "t_sum " <> _,
    "",
  ] = histogram.render(hist, "t", "") |> string.split("\n")
  assert first == count && second == count && infinity == count
  let assert Ok(value) = int.parse(count)
  value
}

//// Each duration observation updates just the sum and one disjoint bucket.
//// Only a scrape computes cumulative counts.

import albedo_process/atomic.{type Atomic}
import gleam/bool
import gleam/float
import gleam/int
import gleam/list
import gleam/string

pub opaque type Histogram {
  Histogram(cells: Atomic, bounds_us: List(Int), limits: List(String))
}

const sum_us = 1

const first_bucket = 2

/// The registry supplies a short, strictly increasing list of positive
/// millisecond bounds. The last cell counts everything above the final bound.
pub fn new(bounds_ms: List(Int)) -> Histogram {
  let limits =
    list.map(bounds_ms, fn(ms) { float.to_string(int.to_float(ms) /. 1000.0) })
  Histogram(
    atomic.new_unsigned(first_bucket + list.length(bounds_ms)),
    list.map(bounds_ms, fn(ms) { ms * 1000 }),
    list.append(limits, ["+Inf"]),
  )
}

pub fn observe(histogram: Histogram, elapsed_us: Int) -> Nil {
  use <- bool.guard(elapsed_us < 0, Nil)
  let index = bucket(histogram.bounds_us, elapsed_us, first_bucket)
  atomic.add(histogram.cells, sum_us, elapsed_us)
  atomic.add(histogram.cells, index, 1)
}

fn bucket(bounds: List(Int), elapsed_us: Int, index: Int) -> Int {
  case bounds {
    [limit, ..rest] if elapsed_us > limit -> bucket(rest, elapsed_us, index + 1)
    _ -> index
  }
}

/// The registry owns HELP/TYPE and supplies static, unbraced labels. Read each
/// bucket once so cumulative counts never decrease and +Inf equals _count even
/// during writes. The sum is a separate live read, not a transactional snapshot.
pub fn render(histogram: Histogram, name: String, labels: String) -> String {
  let #(prefix, suffix) = case labels {
    "" -> #("", "")
    _ -> #(labels <> ",", "{" <> labels <> "}")
  }
  let bucket_prefix = name <> "_bucket{" <> prefix <> "le=\""
  let #(_, count, lines) =
    list.fold(histogram.limits, #(first_bucket, 0, []), fn(acc, limit) {
      let total = acc.1 + atomic.get(histogram.cells, acc.0)
      let line =
        bucket_prefix <> limit <> "\"} " <> int.to_string(total) <> "\n"
      #(acc.0 + 1, total, [line, ..acc.2])
    })
  let sum = int.to_float(atomic.get(histogram.cells, sum_us)) /. 1_000_000.0
  let count_line =
    name <> "_count" <> suffix <> " " <> int.to_string(count) <> "\n"
  let sum_line = name <> "_sum" <> suffix <> " " <> float.to_string(sum) <> "\n"
  [sum_line, count_line, ..lines] |> list.reverse |> string.concat
}

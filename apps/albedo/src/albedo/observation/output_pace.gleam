//// How fast the block now streaming arrives, and so how often its held text
//// and thinking deltas are published. A block is a reply's thinking or one
//// of its text parts: the deltas of one run and message id.
////
//// The rate is the bytes of the block's deltas over about the last second,
//// at about 4 bytes a token, counted after the window's first delta over the
//// time since it: a steady stream measures its own rate, not one delta more.
//// Under `Capped`, a block that passes 200 tokens a second is published once
//// a second until it drops under 150, so it does not flap at the edge. Under
//// `Off`, the block is not published at all; a block that had a delta
//// unpublished stays so until it ends, since a watcher that missed part of
//// it cannot append to it.

import albedo/platform/settings/live_output.{type Mode}
import gleam/bool
import gleam/int
import gleam/list

pub opaque type Pace {
  Pace(
    run: String,
    message: String,
    /// Bytes counted per `bucket_ms`, newest first.
    buckets: List(Bucket),
    slow: Bool,
    silent: Bool,
  )
}

/// The deltas of one `bucket_ms`: their bytes, and when the first came and
/// its size.
type Bucket {
  Bucket(index: Int, bytes: Int, first_at: Int, first_bytes: Int)
}

/// Deltas reach a client at most once a frame; a terminal draws no faster.
const frame_ms = 16

/// How often a reply too fast to read is published.
const preview_ms = 1000

const bucket_ms = 100

const window_ms = 1000

/// The shortest span a rate is measured over, so a burst the transport merged
/// from several tokens is not measured over a few milliseconds.
const shortest_ms = 250

/// 200 tokens a second starts the slow preview.
const enter_bytes_per_second = 800

/// Under 150 tokens a second ends it.
const leave_bytes_per_second = 600

pub fn new() -> Pace {
  Pace(run: "", message: "", buckets: [], slow: False, silent: False)
}

/// Counts `bytes` of message `message` of run `run`, arriving at `now`
/// (monotonic milliseconds) under `mode`. Another block starts afresh.
pub fn observe(
  pace: Pace,
  mode: Mode,
  run: String,
  message: String,
  now: Int,
  bytes: Int,
) -> Pace {
  let pace = case pace.run == run && pace.message == message {
    True -> pace
    False -> Pace(..new(), run:, message:)
  }
  let index = now / bucket_ms
  let oldest = index - window_ms / bucket_ms
  let buckets = case pace.buckets {
    [newest, ..older] if newest.index == index -> [
      Bucket(..newest, bytes: newest.bytes + bytes),
      ..older
    ]
    older -> [
      Bucket(index:, bytes:, first_at: now, first_bytes: bytes),
      ..list.take_while(older, fn(bucket) { bucket.index > oldest })
    ]
  }
  let rate = rate(buckets, now)
  let slow = case mode, pace.slow {
    live_output.Capped, True -> rate >= leave_bytes_per_second
    live_output.Capped, False -> rate > enter_bytes_per_second
    _, _ -> False
  }
  Pace(..pace, buckets:, slow:, silent: pace.silent || mode == live_output.Off)
}

/// Bytes a second after the first delta still in the window, over the time
/// since it.
fn rate(buckets: List(Bucket), now: Int) -> Int {
  case list.last(buckets) {
    Ok(first) -> {
      let total =
        list.fold(buckets, 0, fn(total, bucket) { total + bucket.bytes })
      { total - first.first_bytes }
      * 1000
      / int.max(now - first.first_at, shortest_ms)
    }
    Error(Nil) -> 0
  }
}

/// How long held deltas wait before they are published.
pub fn interval(pace: Pace) -> Int {
  use <- bool.guard(pace.slow || pace.silent, preview_ms)
  frame_ms
}

/// The block is past the cap and published as a slow preview.
pub fn slow(pace: Pace) -> Bool {
  pace.slow
}

/// The block's deltas are kept for the active output and not published.
pub fn silent(pace: Pace) -> Bool {
  pace.silent
}

/// Deltas held under `before` go out before one counted under `after`: the
/// block changed, the slow preview ended, or publishing stopped.
pub fn changed(before: Pace, after: Pace) -> Bool {
  before.run != after.run
  || before.message != after.message
  || interval(after) < interval(before)
  || before.silent != after.silent
}

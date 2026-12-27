//// The pace of a streaming reply (`observation/output_pace`): under `capped`
//// a reply past 200 tokens a second is published once a second until it
//// drops under 150, under `stream` it never is, and under `off` a reply is
//// not published, and stays so until it ends.

import albedo/observation/output_pace.{type Pace}
import albedo/platform/settings/live_output.{type Mode, Capped, Off, Stream}
import albedo_property
import gleam/int
import qcheck

/// `bytes`-sized deltas of message "m" every `every` ms from `from` for
/// `count` deltas.
fn feed(
  pace: Pace,
  mode: Mode,
  from: Int,
  every: Int,
  bytes: Int,
  count: Int,
) -> Pace {
  int.range(from: 0, to: count, with: pace, run: fn(pace, index) {
    output_pace.observe(pace, mode, "r", "m", from + index * every, bytes)
  })
}

pub fn a_fast_reply_is_a_slow_preview_under_capped_test() -> Nil {
  // 40 bytes every 10 ms is 4000 bytes, about 1000 tokens, a second.
  let pace = feed(output_pace.new(), Capped, 0, 10, 40, 100)
  assert output_pace.slow(pace)
  assert output_pace.interval(pace) == 1000
  assert !output_pace.silent(pace)
}

pub fn a_fast_reply_streams_every_frame_under_stream_test() -> Nil {
  let pace = feed(output_pace.new(), Stream, 0, 10, 40, 100)
  assert !output_pace.slow(pace)
  assert output_pace.interval(pace) == 16
}

pub fn a_reply_that_a_person_can_read_streams_every_frame_test() -> Nil {
  // 8 bytes every 50 ms is 160 bytes, about 40 tokens, a second.
  let pace = feed(output_pace.new(), Capped, 0, 50, 8, 100)
  assert !output_pace.slow(pace)
  assert output_pace.interval(pace) == 16
}

/// Between 150 and 200 tokens a second a reply keeps what it was.
pub fn the_preview_does_not_flap_at_the_edge_test() -> Nil {
  let fast = feed(output_pace.new(), Capped, 0, 10, 10, 100)
  assert output_pace.slow(fast)
  // 7 bytes every 10 ms: 700 bytes a second, under 200 tokens.
  let edge = feed(fast, Capped, 1000, 10, 7, 200)
  assert output_pace.slow(edge)
  let calm = feed(edge, Capped, 3000, 10, 4, 200)
  assert !output_pace.slow(calm)
  let back = feed(calm, Capped, 5000, 10, 7, 200)
  assert !output_pace.slow(back)
}

pub fn an_unpublished_reply_stays_unpublished_until_it_ends_test() -> Nil {
  let off = feed(output_pace.new(), Off, 0, 50, 8, 10)
  assert output_pace.silent(off)
  assert output_pace.interval(off) == 1000
  let still = output_pace.observe(off, Stream, "r", "m", 600, 8)
  assert output_pace.silent(still)
  assert !output_pace.changed(off, still)
  let next = output_pace.observe(still, Stream, "r", "n", 700, 8)
  assert !output_pace.silent(next)
  assert output_pace.changed(still, next)
}

pub fn turning_off_mid_reply_stops_publishing_at_once_test() -> Nil {
  let on = feed(output_pace.new(), Stream, 0, 50, 8, 10)
  let off = output_pace.observe(on, Off, "r", "m", 600, 8)
  assert output_pace.silent(off)
  assert output_pace.changed(on, off)
}

/// Held deltas go out early when the preview ends, and not when it starts.
pub fn the_end_of_a_preview_publishes_what_it_held_test() -> Nil {
  let fast = feed(output_pace.new(), Capped, 0, 10, 40, 100)
  let calm = feed(fast, Capped, 1000, 100, 4, 20)
  assert output_pace.changed(fast, calm)
  let early = feed(output_pace.new(), Capped, 0, 10, 40, 10)
  assert !output_pace.changed(early, fast)
}

/// A steady reply at 170 tokens a second, 68 bytes every 100 ms, is not a
/// preview: its first two hundred milliseconds hold three deltas.
pub fn a_reply_just_under_the_cap_streams_every_frame_test() -> Nil {
  let pace = feed(output_pace.new(), Capped, 0, 100, 68, 30)
  assert !output_pace.slow(pace)
}

/// A steady reply at 200 tokens a second or less is never slow, at any delta;
/// one over 200 is slow once a second of it has arrived.
pub fn a_steady_reply_is_judged_by_its_rate_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use #(every, target, from) <- albedo_property.run(
    300,
    qcheck.tuple3(
      qcheck.bounded_int(1, 400),
      qcheck.from_generators(qcheck.bounded_int(50, 800), [
        qcheck.bounded_int(801, 8000),
      ]),
      qcheck.bounded_int(0, 99),
    ),
  )
  let bytes = int.max(1, target * every / 1000)
  let rate = bytes * 1000 / every
  let last =
    int.range(
      from: 0,
      to: 1500 / every + 1,
      with: output_pace.new(),
      run: fn(pace, index) {
        let pace =
          output_pace.observe(
            pace,
            Capped,
            "r",
            "m",
            from + index * every,
            bytes,
          )
        assert rate > 800 || !output_pace.slow(pace)
        pace
      },
    )
  assert rate <= 800 || output_pace.slow(last)
}

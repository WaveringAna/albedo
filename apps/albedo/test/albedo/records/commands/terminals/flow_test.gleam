import albedo/records/commands/terminals/flow
import gleam/option.{None}

pub fn only_a_valid_cumulative_receipt_reopens_a_full_window_test() -> Nil {
  let sent = 163_840
  assert !flow.full(None, sent)
  assert flow.receipt(None, sent, 1, 0) == None
  let start = flow.receipt(None, sent, 0, 0)
  assert flow.full(start, sent)
  assert flow.receipt(start, sent, sent + 1, 1) == start
  let progress = flow.receipt(start, sent, 16_384, 200)
  assert !flow.full(progress, sent)
  assert flow.receipt(progress, sent, 0, 210) == progress
  assert flow.receipt(progress, sent, 16_384, 210) == progress
}

pub fn the_window_tracks_throughput_between_receipts_within_bounds_test() -> Nil {
  let start = flow.receipt(None, 0, 0, 0)
  let first = flow.receipt(start, 163_840, 16_384, 1000)
  let fast = flow.receipt(first, 163_840, 81_920, 1040)
  assert !flow.full(fast, 81_920 + 300_000)
  assert flow.full(fast, 81_920 + 400_000)
  let burst = flow.receipt(fast, 220_000, 147_456, 1040)
  assert flow.full(burst, 147_456 + 786_432)
  let slow = flow.receipt(burst, 300_000, 212_992, 2040)
  assert !flow.full(slow, 212_992 + 163_839)
  assert flow.full(slow, 212_992 + 163_840)
}

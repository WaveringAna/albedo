//// Live output receipts from one terminal viewer. A viewer that does not
//// send an initial zero keeps the original mailbox-only flow control.

import gleam/int
import gleam/option.{type Option, None, Some}

const minimum = 163_840

const maximum = 786_432

const sample_bytes = 65_536

const target_ms = 220

pub opaque type Progress {
  Progress(parsed: Int, window: Int, start: Int, since: Int)
}

pub fn full(progress: Option(Progress), sent: Int) -> Bool {
  case progress {
    None -> False
    Some(p) -> sent - p.parsed >= p.window
  }
}

/// Ignore duplicate receipts and counts beyond the bytes sent to this viewer.
pub fn receipt(
  progress: Option(Progress),
  sent: Int,
  bytes: Int,
  now: Int,
) -> Option(Progress) {
  case progress {
    None if bytes == 0 -> Some(Progress(0, minimum, 0, now))
    None -> None
    Some(p) if bytes <= p.parsed || bytes > sent -> progress
    Some(p) -> Some(advance(p, bytes, now))
  }
}

// Start timing at the first positive receipt, not when the socket opened.
fn advance(p: Progress, bytes: Int, now: Int) -> Progress {
  let count = bytes - p.start
  case p.parsed, count {
    0, _ -> Progress(bytes, minimum, bytes, now)
    _, n if n < sample_bytes -> Progress(..p, parsed: bytes)
    _, _ -> {
      let duration = int.max(1, now - p.since)
      let window = int.clamp(count * target_ms / duration, minimum, maximum)
      Progress(bytes, window, bytes, now)
    }
  }
}

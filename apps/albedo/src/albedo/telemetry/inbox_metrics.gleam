//// Aggregate the update's returned timestamps before commit. The writer
//// retains one fixed-size callback for a batch, never its rows or ids.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_sdk/store
import gleam/bool
import sqlight

pub opaque type Batch {
  Disabled
  Ages(unknown: Int, under_second: Int, under_minute: Int, minute_plus: Int)
}

@internal
pub fn start() -> Batch {
  use <- bool.guard(!metrics.enabled(), Disabled)
  Ages(0, 0, 0, 0)
}

/// These are persisted wall timestamps, not a monotonic timer. They include
/// intentional waits, and the sender's clock can be ahead of the recipient's.
@internal
pub fn consumed(batch: Batch, created_at: Int, delivered_at: Int) -> Batch {
  case batch {
    Disabled -> Disabled
    Ages(..) if created_at <= 0 || created_at > delivered_at ->
      Ages(..batch, unknown: batch.unknown + 1)
    Ages(..) if delivered_at - created_at < 1000 ->
      Ages(..batch, under_second: batch.under_second + 1)
    Ages(..) if delivered_at - created_at < 60_000 ->
      Ages(..batch, under_minute: batch.under_minute + 1)
    Ages(..) -> Ages(..batch, minute_plus: batch.minute_plus + 1)
  }
}

@internal
pub fn after_commit(connection: sqlight.Connection, batch: Batch) -> Nil {
  case batch {
    Disabled -> Nil
    Ages(unknown, under_second, under_minute, minute_plus) -> {
      let total = unknown + under_second + under_minute + minute_plus
      use <- bool.guard(total == 0, Nil)
      store.after_commit(connection, fn() {
        metrics.add(metric.InboxConsumed, total)
        metrics.add(metric.InboxConsumedAgeUnknown, unknown)
        metrics.add(metric.InboxConsumedAgeUnderSecond, under_second)
        metrics.add(metric.InboxConsumedAgeUnderMinute, under_minute)
        metrics.add(metric.InboxConsumedAgeMinutePlus, minute_plus)
      })
    }
  }
}

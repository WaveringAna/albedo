//// Schedule wake timing and due occurrence age, independent of dispatch outcomes.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import gleam/int
import gleam/option.{type Option, None, Some}

/// Match the scaled delay that albedo_clock.send_after applies to tick_ms.
pub fn tick_due_us(tick_ms: Int) -> Option(Int) {
  option.map(metrics.timer(), fn(now) {
    now + albedo_clock.delay_ms(tick_ms) * 1000
  })
}

pub fn tick_lateness(due_us: Option(Int)) -> Nil {
  case due_us {
    None -> Nil
    Some(due) ->
      metrics.observe_us(
        metric.ScheduleTickLateness,
        int.max(0, albedo_clock.monotonic_us() - due),
      )
  }
}

/// Age at the query's wall-clock cutoff, not time spent dispatching.
pub fn occurrence_age(cutoff_seconds: Int, next_at: Int) -> Nil {
  metrics.count(case cutoff_seconds - next_at {
    age if age < 60 -> metric.ScheduleAgeUnderMinute
    age if age < 3600 -> metric.ScheduleAgeUnderHour
    _ -> metric.ScheduleAgeHourPlus
  })
}

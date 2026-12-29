//// Wall timestamps and elapsed-time deadlines use distinct clocks. Read the
//// system clock for a timestamp you store or show, and the monotonic clock
//// for a duration or a deadline: a change to the wall clock does not move it.
//// Each reading names its native unit, which the VM otherwise leaves to the
//// platform.

import albedo_protect
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/result
import gleam/string

type Unit {
  Microsecond
  Millisecond
  Second
}

@external(erlang, "erlang", "system_time")
fn system_time(unit: Unit) -> Int

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: Unit) -> Int

@external(erlang, "os", "system_time")
fn os_system_time(unit: Unit) -> Int

pub fn system_ms() -> Int {
  system_time(Millisecond)
}

pub fn system_seconds() -> Int {
  system_time(Second)
}

pub fn monotonic_ms() -> Int {
  monotonic_time(Millisecond)
}

/// Elapsed time at microsecond resolution, for measurements.
pub fn monotonic_us() -> Int {
  monotonic_time(Microsecond)
}

/// The operating system's wall clock, which the VM's own `system_ms` can
/// drift from while it corrects a time warp.
pub fn os_system_ms() -> Int {
  os_system_time(Millisecond)
}

/// A timer's delay: `milliseconds`, divided by the scale `set_scale` gave
/// this VM. `send_after` and `sleep` go through it, and so should every other
/// timer or wait a test may want to run faster.
pub fn delay_ms(milliseconds: Int) -> Int {
  use <- bool.guard(when: milliseconds <= 0, return: milliseconds)
  case scale() {
    1 -> milliseconds
    scale -> int.max(1, milliseconds / scale)
  }
}

/// Runs this VM's timers `scale` times faster: `delay_ms` divides every delay
/// by it. A test sets it once, before it starts the timers it speeds up. A
/// scale of 1 or less restores real time. The scale is a persistent term, so
/// each change costs the VM a global scan; do not change it often.
pub fn set_scale(scale: Int) -> Nil {
  case scale > 1 {
    True -> persistent_term_put(scale_key(), scale)
    False -> {
      let _erased = persistent_term_erase(scale_key())
      Nil
    }
  }
}

/// The scale `set_scale` gave this VM, 1 until it is set.
pub fn scale() -> Int {
  persistent_term_get(scale_key(), 1)
}

/// The persistent term that holds the scale, `{albedo_clock, scale}`.
type ScaleKey {
  AlbedoClock(ScaleField)
}

type ScaleField {
  Scale
}

fn scale_key() -> ScaleKey {
  AlbedoClock(Scale)
}

@external(erlang, "persistent_term", "get")
fn persistent_term_get(key: ScaleKey, default: Int) -> Int

@external(erlang, "persistent_term", "put")
fn persistent_term_put(key: ScaleKey, value: Int) -> Nil

@external(erlang, "persistent_term", "erase")
fn persistent_term_erase(key: ScaleKey) -> Bool

pub fn send_after(
  subject: process.Subject(message),
  milliseconds: Int,
  message: message,
) -> process.Timer {
  process.send_after(subject, delay_ms(milliseconds), message)
}

/// Whether `timer` has yet to fire and was not cancelled.
pub fn pending(timer: process.Timer) -> Bool {
  decode.run(read_timer(timer), decode.int) |> result.is_ok
}

/// The milliseconds left on `timer`, or `false` once it fired or was
/// cancelled.
@external(erlang, "erlang", "read_timer")
fn read_timer(timer: process.Timer) -> Dynamic

pub fn sleep(milliseconds: Int) -> Nil {
  process.sleep(delay_ms(milliseconds))
}

/// Local calendar fields for a system timestamp in milliseconds.
pub type LocalParts {
  LocalParts(
    date: #(Int, Int, Int),
    time: #(Int, Int, Int),
    weekday: Int,
    offset_minutes: Int,
  )
}

pub fn local_parts(milliseconds: Int) -> LocalParts {
  let local = system_time_to_local_time(milliseconds, Millisecond)
  let utc = system_time_to_universal_time(milliseconds, Millisecond)
  let offset =
    {
      datetime_to_gregorian_seconds(local) - datetime_to_gregorian_seconds(utc)
    }
    / 60
  LocalParts(local.0, local.1, day_of_the_week(local.0), offset)
}

pub fn utc_parts(seconds: Int) -> DateTime {
  system_time_to_universal_time(seconds, Second)
}

type DateTime =
  #(#(Int, Int, Int), #(Int, Int, Int))

@external(erlang, "calendar", "system_time_to_local_time")
fn system_time_to_local_time(time: Int, unit: Unit) -> DateTime

@external(erlang, "calendar", "system_time_to_universal_time")
fn system_time_to_universal_time(time: Int, unit: Unit) -> DateTime

@external(erlang, "calendar", "datetime_to_gregorian_seconds")
fn datetime_to_gregorian_seconds(datetime: DateTime) -> Int

@external(erlang, "calendar", "day_of_the_week")
fn day_of_the_week(date: #(Int, Int, Int)) -> Int

/// Milliseconds since the epoch for an RFC 3339 timestamp, or `Error(Nil)`
/// for text `calendar` refuses.
pub fn parse_rfc3339(text: String) -> Result(Int, Nil) {
  albedo_protect.rescue(fn() {
    rfc3339_to_system_time(charlist.from_string(text), [Unit(Millisecond)])
  })
  |> result.replace_error(Nil)
}

/// RFC 3339 UTC text with millisecond precision for milliseconds since the
/// epoch, such as `2026-11-16T12:00:00.000Z`. Negative times clamp to the
/// epoch.
pub fn format_rfc3339(milliseconds: Int) -> String {
  system_time_to_rfc3339(int.max(0, milliseconds), [
    Unit(Millisecond),
    Offset(charlist.from_string("Z")),
  ])
  |> charlist.to_string
}

type TimeOption {
  /// `{unit, Unit}`.
  Unit(Unit)
  /// `{offset, Offset}`.
  Offset(Charlist)
}

@external(erlang, "calendar", "rfc3339_to_system_time")
fn rfc3339_to_system_time(text: Charlist, options: List(TimeOption)) -> Int

@external(erlang, "calendar", "system_time_to_rfc3339")
fn system_time_to_rfc3339(time: Int, options: List(TimeOption)) -> Charlist

/// System timestamp in milliseconds formatted as UTC ISO-8601
/// (`YYYY-MM-DDTHH:MM:SSZ`).
pub fn utc_iso(milliseconds: Int) -> String {
  system_time_to_rfc3339(int.max(0, milliseconds) / 1000, [
    Unit(Second),
    Offset(charlist.from_string("Z")),
  ])
  |> charlist.to_string
}

/// A moment in the daemon machine's local time with its offset and weekday
/// ("Sun Nov 1 2026, 8:53am UTC-5"). It never says "today", so a header that
/// shows it reads the same on every later request.
pub fn local_text(ms: Int) -> String {
  let LocalParts(
    #(year, month_number, day),
    #(hour, minute, _),
    weekday,
    offset,
  ) = local_parts(ms)
  let weekday = case weekday {
    1 -> "Mon"
    2 -> "Tue"
    3 -> "Wed"
    4 -> "Thu"
    5 -> "Fri"
    6 -> "Sat"
    _ -> "Sun"
  }
  weekday
  <> " "
  <> month(month_number)
  <> " "
  <> int.to_string(day)
  <> " "
  <> int.to_string(year)
  <> ", "
  <> time_text(hour, minute, offset)
}

fn two(value: Int) -> String {
  string.pad_start(int.to_string(value), 2, "0")
}

fn month(value: Int) -> String {
  case value {
    1 -> "Jan"
    2 -> "Feb"
    3 -> "Mar"
    4 -> "Apr"
    5 -> "May"
    6 -> "Jun"
    7 -> "Jul"
    8 -> "Aug"
    9 -> "Sep"
    10 -> "Oct"
    11 -> "Nov"
    _ -> "Dec"
  }
}

fn time_text(hour: Int, minute: Int, offset: Int) -> String {
  let half = case hour < 12 {
    True -> "am"
    False -> "pm"
  }
  let hour = case hour % 12 {
    0 -> 12
    hour_12 -> hour_12
  }
  int.to_string(hour) <> ":" <> two(minute) <> half <> " " <> zone(offset)
}

fn zone(minutes: Int) -> String {
  case minutes {
    0 -> "UTC"
    _ -> {
      let sign = case minutes < 0 {
        True -> "-"
        False -> "+"
      }
      let minutes = int.absolute_value(minutes)
      "UTC"
      <> sign
      <> int.to_string(minutes / 60)
      <> case minutes % 60 {
        0 -> ""
        rest -> ":" <> two(rest)
      }
    }
  }
}

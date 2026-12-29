//// The request header, LCM and Discord stamps across daylight-saving changes
//// and fractional offsets. Each zone needs its own VM, since libc caches TZ.
//// These bytes appear in cached prefixes and message metadata. RFC 3339
//// parsing is checked in albedo_clock's own tests.

import albedo/assembly/composition/sdk_c_support
import albedo_ext_discord/messages/ingest
import albedo_lcm/graph
import albedo_model as types
import albedo_property
import albedo_sdk/transcript
import gleam/option.{None, Some}
import gleam/string

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn stamps_match_native_timezone_vectors_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  sdk_c_support.zone("America/New_York", "new_york")
  sdk_c_support.zone("Asia/Kathmandu", "kathmandu")
  sdk_c_support.zone("UTC", "utc")
  sdk_c_support.zone("America/St_Johns", "newfoundland")
}

/// The first line `transcript.stamp` puts before a user message.
fn header(ms: Int) -> String {
  let assert types.User(text) = transcript.stamp(types.User("hello"), Some(ms))
  let assert Ok(#(header, "hello")) = string.split_once(text, "\n")
  header
}

pub fn new_york() -> Nil {
  // Late on Nov 30 in New York is already Dec 1 in UTC.
  assert header(1_796_100_182_000)
    == "[2026-12-01T04:43:02Z · Mon Nov 30 2026, 11:43pm UTC-5]"
  assert transcript.stamp(
      types.ToolOutput("c1", "ok", []),
      Some(1_796_100_182_000),
    )
    == types.ToolOutput(
      "c1",
      "[2026-12-01T04:43:02Z · Mon Nov 30 2026, 11:43pm UTC-5]\nok",
      [],
    )
  // The hour that repeats at the fall-back keeps its order in UTC.
  assert header(1_793_509_200_000)
    == "[2026-11-01T05:00:00Z · Sun Nov 1 2026, 1:00am UTC-4]"
  assert header(1_793_512_800_000)
    == "[2026-11-01T06:00:00Z · Sun Nov 1 2026, 1:00am UTC-5]"
  assert ingest.local_stamp(Some("2026-02-30T00:00:00Z"), 1_767_225_600_000)
    == "Mar 1 2026 7:00pm UTC-5"
  assert graph.stamp(1_772_953_140_000) == "Sun Mar 8 2026, 1:59am UTC-5"
  assert graph.stamp(1_772_953_200_000) == "Sun Mar 8 2026, 3:00am UTC-4"
  assert graph.stamp(1_793_512_740_000) == "Sun Nov 1 2026, 1:59am UTC-4"
  assert graph.stamp(1_793_512_800_000) == "Sun Nov 1 2026, 1:00am UTC-5"
  assert graph.stamp(1_767_243_600_000) == "Thu Jan 1 2026, 12:00am UTC-5"
  assert graph.stamp(1_767_286_800_000) == "Thu Jan 1 2026, 12:00pm UTC-5"
  assert ingest.local_stamp(Some("2026-03-08T06:59:00Z"), 1_798_822_800_000)
    == "Mar 8 2026 1:59am UTC-5"
  assert ingest.local_stamp(Some("2026-03-08T07:00:00Z"), 1_798_822_800_000)
    == "Mar 8 2026 3:00am UTC-4"
  assert ingest.local_stamp(Some("2026-11-01T05:59:00Z"), 1_798_822_800_000)
    == "Nov 1 2026 1:59am UTC-4"
  assert ingest.local_stamp(Some("2026-11-01T06:00:00Z"), 1_798_822_800_000)
    == "Nov 1 2026 1:00am UTC-5"
  assert ingest.local_stamp(Some("2026-01-01T05:00:00Z"), 1_767_286_800_000)
    == "12:00am UTC-5"
  assert ingest.local_stamp(None, 1_767_286_800_000) == "12:00pm UTC-5"
  assert ingest.local_stamp(Some("malformed"), 1_767_286_800_000)
    == "12:00pm UTC-5"
  assert ingest.local_stamp(Some("2025-12-31T17:00:00Z"), 1_767_286_800_000)
    == "Dec 31 2025 12:00pm UTC-5"
  assert ingest.local_stamp(Some("2026-01-02T17:00:00Z"), 1_767_286_800_000)
    == "Jan 2 12:00pm UTC-5"
}

pub fn kathmandu() -> Nil {
  assert graph.stamp(1_767_225_600_000) == "Thu Jan 1 2026, 5:45am UTC+5:45"
  assert ingest.local_stamp(Some("2026-01-01T00:00:00Z"), 1_767_225_600_000)
    == "5:45am UTC+5:45"
}

pub fn utc() -> Nil {
  assert header(1_794_590_643_000) == "[2026-11-13T17:24:03Z]"
  assert graph.stamp(1_767_225_600_000) == "Thu Jan 1 2026, 12:00am UTC"
  assert ingest.local_stamp(None, 1_767_225_600_000) == "12:00am UTC"
}

pub fn newfoundland() -> Nil {
  assert graph.stamp(1_767_225_600_000) == "Wed Dec 31 2025, 8:30pm UTC-3:30"
}

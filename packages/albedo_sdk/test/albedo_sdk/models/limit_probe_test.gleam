//// A recorded limit can outlive the provider's own: the provider may lift it
//// before the reset it named. The defects: a stale mark that rotation never
//// tries again, a fresh mark tried on every request, and a success that
//// leaves the mark, or that clears a newer mark recorded meanwhile.

import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_protect
import albedo_sdk/accounts
import albedo_sdk/auth_accounts
import albedo_sdk/credentials
import albedo_sdk/key_environment
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/result

const now = 10_000_000

pub fn a_stale_limit_is_tried_before_newer_ones_test() -> Nil {
  let fresh = now - 1000
  let stale = now - accounts.probe_interval
  let entries = [
    accounts.Entry("open", "a", False, 0, 0),
    accounts.Entry("soon-fresh", "b", False, now + 1000, fresh),
    accounts.Entry("late-stale", "c", False, now + 9000, stale),
    accounts.Entry("later-stale", "d", False, now + 9500, stale),
    accounts.Entry("unknown", "e", False, now + 2000, 0),
  ]
  assert accounts.order(entries, "session", None, now)
    == ["open", "unknown", "late-stale", "later-stale", "soon-fresh"]
  // Once every mark is fresh, the soonest reset goes first again.
  let fresh_entries = [
    accounts.Entry("late", "c", False, now + 9000, fresh),
    accounts.Entry("soon", "b", False, now + 1000, fresh),
  ]
  assert accounts.order(fresh_entries, "session", None, now) == ["soon", "late"]
}

pub fn only_an_open_or_stale_limit_is_ready_test() -> Nil {
  let limit = fn(at) {
    "{\"limitedUntil\":"
    <> int.to_string(now + 60_000)
    <> case at {
      Some(at) -> ",\"limitedAt\":" <> int.to_string(at)
      None -> ""
    }
    <> "}"
  }
  assert accounts.ready(parse("{}"), None, now)
  assert accounts.ready(parse("{\"limitedUntil\":5}"), None, now)
  assert !accounts.ready(parse(limit(Some(now - 1000))), None, now)
  assert accounts.ready(
    parse(limit(Some(now - accounts.probe_interval))),
    None,
    now,
  )
  // A mark from before marks recorded their time.
  assert accounts.ready(parse(limit(None)), None, now)
}

pub fn a_success_lifts_only_the_limit_it_was_selected_under_test() -> Nil {
  use dir <- with_temp_dir("lift")
  let path = albedo_file.join(dir, "creds.json")
  let until = albedo_clock.system_ms() + 3_600_000
  let assert Ok(Nil) =
    albedo_file.write(path, <<
      "{\"accounts\":{\"store\":[{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\"}]}}":utf8,
    >>)
  let assert Ok([account]) = credentials.accounts(dir, "store", access())
  let assert Ok(Nil) = credentials.mark(account, until, None)
  let assert Ok([limited]) = credentials.accounts(dir, "store", access())
  let marked = stored(path)
  assert dict.has_key(marked, "limitedAt")

  // A newer mark recorded after this snapshot was taken stays.
  let assert Ok(Nil) = credentials.mark(limited, until + 1000, None)
  credentials.lift(limited, None)
  let kept = stored(path)
  assert dict.has_key(kept, "limitedUntil")

  let assert Ok([current]) = credentials.accounts(dir, "store", access())
  credentials.lift(current, None)
  let lifted = stored(path)
  assert !dict.has_key(lifted, "limitedUntil")
  assert !dict.has_key(lifted, "limitedAt")
  assert dict.get(lifted, "access") == Ok(dynamic.string("a"))
}

/// A provider can name the same reset twice. A request probing the older
/// mark succeeds after another was refused and re-marked for that reset: the
/// newer mark stays.
pub fn a_success_keeps_a_newer_mark_for_the_same_reset_test() -> Nil {
  use dir <- with_temp_dir("lift_same_reset")
  let path = albedo_file.join(dir, "creds.json")
  let until = albedo_clock.system_ms() + 3_600_000
  let assert Ok(Nil) =
    albedo_file.write(path, <<
      "{\"accounts\":{\"store\":[{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\",\"limitedUntil\":":utf8,
      int.to_string(until):utf8,
      ",\"limitedAt\":1}]}}":utf8,
    >>)
  let assert Ok([probe]) = credentials.accounts(dir, "store", access())
  let assert Ok(Nil) = credentials.mark(probe, until, None)
  let remarked = accounts.mark_of(raw(path), None)
  assert remarked.until == until && remarked.at > 1

  credentials.lift(probe, None)
  assert accounts.mark_of(raw(path), None) == remarked

  let assert Ok([current]) = credentials.accounts(dir, "store", access())
  credentials.lift(current, None)
  assert accounts.mark_of(raw(path), None) == accounts.Mark(0, 0)
}

pub fn lifting_one_meter_keeps_the_others_test() -> Nil {
  use dir <- with_temp_dir("lift_meter")
  let path = albedo_file.join(dir, "creds.json")
  let until = albedo_clock.system_ms() + 3_600_000
  let assert Ok(Nil) =
    albedo_file.write(path, <<
      "{\"accounts\":{\"store\":[{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\"}]}}":utf8,
    >>)
  let assert Ok([account]) = credentials.accounts(dir, "store", access())
  let assert Ok(Nil) = credentials.mark(account, until, Some("claude"))
  let assert Ok(Nil) = credentials.mark(account, until, Some("gemini"))
  let assert Ok([limited]) = credentials.accounts(dir, "store", access())
  credentials.lift(limited, Some("claude"))
  let value = raw(path)
  assert accounts.until_of(value, Some("claude")) == 0
  assert accounts.until_of(value, Some("gemini")) == until
}

pub fn a_success_lifts_a_noted_limit_test() -> Nil {
  let scope = "probe-" <> ids.random_hex(6)
  let until = albedo_clock.system_ms() + 60_000
  accounts.note(scope, "env:KEY", until)
  let at = accounts.noted_at(scope, "env:KEY")
  assert accounts.noted(scope, "env:KEY") == until
  assert at > 0
  accounts.lift_note(scope, "env:KEY", accounts.Mark(until + 1, at))
  assert accounts.noted(scope, "env:KEY") == until
  accounts.lift_note(scope, "env:KEY", accounts.Mark(until, at))
  assert accounts.noted(scope, "env:KEY") == 0
}

/// The same reset noted again after a probe's snapshot survives a lift from
/// that snapshot.
pub fn a_success_keeps_a_newer_note_for_the_same_reset_test() -> Nil {
  let scope = "probe-" <> ids.random_hex(6)
  let until = albedo_clock.system_ms() + 60_000
  accounts.note(scope, "env:KEY", until)
  let remarked = accounts.noted_at(scope, "env:KEY")
  accounts.lift_note(scope, "env:KEY", accounts.Mark(until, remarked - 1))
  assert accounts.noted(scope, "env:KEY") == until
  assert accounts.noted_at(scope, "env:KEY") == remarked
  accounts.lift_note(scope, "env:KEY", accounts.Mark(until, remarked))
  assert accounts.noted(scope, "env:KEY") == 0
}

/// The manual clear drops every mark of the named account, and only its.
pub fn clearing_an_account_limit_leaves_its_siblings_test() -> Nil {
  use dir <- with_temp_dir("clear")
  let path = albedo_file.join(dir, "creds.json")
  let marks =
    "\"limitedUntil\":99999999999999,\"limitedAt\":1,\"limitedMeters\":{\"m\":99999999999999}"
  let assert Ok(Nil) =
    albedo_file.write(path, <<
      "{\"accounts\":{\"openai\":[{\"type\":\"key\",\"_albedo_account_id\":\"0190a000-0000-7000-8000-000000000001\",\"apiKey\":\"k1\",\"label\":\"one\",":utf8,
      marks:utf8,
      "},{\"type\":\"key\",\"_albedo_account_id\":\"0190a000-0000-7000-8000-000000000002\",\"apiKey\":\"k2\",\"label\":\"two\",":utf8,
      marks:utf8,
      "}]}}":utf8,
    >>)
  let keys = key_environment.empty()
  let assert Ok(public) =
    auth_accounts.clear_limit(
      dir,
      [],
      "0190a000-0000-7000-8000-000000000001",
      keys,
    )
  assert json.parse(
      public,
      decode.at(["limited_until"], decode.optional(decode.string)),
    )
    == Ok(None)
  let assert Ok(bytes) = albedo_file.read(path)
  let assert Ok([one, two]) =
    json.parse_bits(
      bytes,
      decode.at(["accounts", "openai"], decode.list(decode.dynamic)),
    )
  assert accounts.until_of(one, None) == 0
  assert decode.run(one, decode.at(["limitedAt"], decode.int))
    |> result.is_error
  assert accounts.until_of(two, None) == 99_999_999_999_999
  let assert Error(#(404, "account_unknown", _)) =
    auth_accounts.clear_limit(dir, [], "missing", keys)
  Nil
}

fn access() -> decode.Decoder(String) {
  decode.field("access", decode.string, decode.success)
}

/// The first account stored under `store`, as written.
fn stored(path: String) -> dict.Dict(String, Dynamic) {
  let assert Ok(fields) =
    decode.run(raw(path), decode.dict(decode.string, decode.dynamic))
  fields
}

fn raw(path: String) -> Dynamic {
  let assert Ok(bytes) = albedo_file.read(path)
  let assert Ok([value, ..]) =
    json.parse_bits(
      bytes,
      decode.at(["accounts", "store"], decode.list(decode.dynamic)),
    )
  value
}

fn parse(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

fn with_temp_dir(name: String, body: fn(String) -> a) -> a {
  let dir =
    albedo_file.join("/tmp", "albedo_sdk_" <> name <> "_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(dir)
  albedo_protect.finally(fn() { body(dir) }, fn() {
    let _ = albedo_file.delete_tree(dir)
    Nil
  })
}

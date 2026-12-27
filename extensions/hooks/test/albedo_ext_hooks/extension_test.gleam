//// Whether hooks.json configures a command for an event decides whether a
//// turn step starts a Python helper at all. The E2E suite only writes
//// well-formed files, so the malformed shapes (a file that does not parse, an
//// event that holds something other than a list, a `hooks` member that is
//// not an object) are pinned here.

import albedo_ext_hooks/extension as hooks
import albedo_sdk/helper
import albedo_sdk/hook
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn configured_cases_test() -> Nil {
  let directory = temporary_workspace()
  let cases = [
    #("not json", True),
    #("", True),
    #("{\"hooks\":{\"Stop\":[{\"hooks\":[]}]}}", True),
    #("{\"hooks\":{\"Stop\":[]}}", False),
    #("{\"hooks\":{}}", False),
    #("{\"hooks\":{\"Stop\":\"sh x\"}}", False),
    #("{\"hooks\":{\"Stop\":{\"a\":1}}}", False),
    #("{\"hooks\":{\"Stop\":null}}", False),
    #("{\"hooks\":[]}", True),
    #("{}", True),
    #("[]", True),
    #("{\"hooks\":{\"PreToolUse\":[{}]}}", False),
    #("{\"hooks\":{\"Stop\":[1]}} trailing", True),
    #("{\"other\":1,\"hooks\":{\"Stop\":[0]}}", True),
  ]
  let answers =
    list.map(cases, fn(item) {
      let path = directory <> "/hooks.json"
      write_file(path, item.0)
      #(item.0, hooks.configured(path, "Stop"))
    })
  let missing = hooks.configured(directory <> "/missing.json", "Stop")
  let unreadable = hooks.configured(directory, "Stop")
  cleanup_workspace(directory)
  assert answers == cases
  assert missing == False
  assert unreadable == False
}

pub fn oversized_config_is_configured_and_fails_open_without_spawning_helper_test() -> Nil {
  let directory = temporary_workspace()
  let path = directory <> "/hooks.json"
  let base = "{\"hooks\":{\"Stop\":[]}}"
  let exact_pad = 1_048_576 - string.code_unit_size(base)
  let exact_payload = base <> string.repeat(" ", exact_pad)
  let over_payload = base <> string.repeat(" ", exact_pad + 1)
  let large_payload = base <> string.repeat(" ", 2_000_000)

  // Missing and empty-hook files proceed without starting the helper.
  assert hooks.evaluate(directory <> "/missing.json", "Stop", "", "{}")
    == hook.proceed

  write_file(path, exact_payload)
  assert hooks.configured(path, "Stop") == False
  assert hooks.evaluate(path, "Stop", "", "{}") == hook.proceed

  write_file(path, over_payload)
  assert hooks.configured(path, "Stop") == True
  assert hooks.evaluate(path, "Stop", "", "{}")
    == hook.Verdict(..hook.proceed, notes: [
      "hooks failed open: " <> path <> " exceeds 1048576 bytes",
    ])

  write_file(path, large_payload)
  assert hooks.configured(path, "Stop") == True
  assert hooks.evaluate(path, "Stop", "", "{}")
    == hook.Verdict(..hook.proceed, notes: [
      "hooks failed open: " <> path <> " exceeds 1048576 bytes",
    ])

  cleanup_workspace(directory)
}

fn temporary_workspace() -> String {
  let directory = "/tmp/albedo-hooks-" <> int.to_string(unique())
  let _ = ensure_dir(directory <> "/")
  directory
}

fn cleanup_workspace(path: String) -> Nil {
  let _ = del_dir_r(path)
  Nil
}

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

/// Answers `ok`, which Gleam has no type for.
@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

/// A helper answer the extension cannot read in full ends the turn, whatever
/// the helper's status: the part it dropped may have held a block. Answers it
/// could not ask or parse still fail open, and a whole answer is used as is.
pub fn an_overflowed_helper_fails_closed_test() -> Nil {
  use status <- list.each([0, 1, 2])
  let verdict = hooks.answer(helper.Overflowed(status))
  assert option.is_some(verdict.halt)
  assert verdict.block == None
  let open = hooks.answer(helper.Exited(status, "not a verdict"))
  assert open.halt == None && open.block == None
  assert hooks.answer(helper.Exited(0, "{\"block\":\"no\"}")).block
    == Some("no")
}

pub fn a_plain_matcher_skips_what_it_cannot_match_test() -> Nil {
  let parts = {
    use name <- list.flat_map(["", "a", "b", "ab"])
    [
      #(name, string.contains(_, name)),
      #("^" <> name, string.starts_with(_, name)),
      #(name <> "$", string.ends_with(_, name)),
      #("^" <> name <> "$", fn(subject) { subject == name }),
    ]
  }
  use one <- list.each(parts)
  use other <- list.each(parts)
  use subject <- list.each(["", "a", "b", "ab", "aba"])
  assert hooks.unmatched(group(one.0 <> "|" <> other.0), subject)
    == !{ one.1(subject) || other.1(subject) }
}

pub fn only_a_surely_unmatched_event_starts_no_helper_test() -> Nil {
  let directory = temporary_workspace()
  let path = directory <> "/hooks.json"
  let bash = "{\"matcher\":\"^Bash$\"}"
  use #(groups, starts) <- list.each([
    #("[" <> bash <> "]", False),
    #("[" <> bash <> ",{\"matcher\":\"python\"}]", True),
    #("[" <> bash <> "],\"PreToolUse\":[{}]", True),
    #("[{}]", True),
    #("[{\"matcher\":5}]", True),
    #("[{\"matcher\":\"Bas.\"}]", True),
  ])
  write_file(path, "{\"hooks\":{\"PreToolUse\":" <> groups <> "}}")
  // a started helper fails here, without host resources
  assert { hooks.evaluate(path, "PreToolUse", "python", "{}") != hook.proceed }
    == starts
}

fn group(matcher: String) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("matcher"), dynamic.string(matcher)),
  ])
}

//// What a profile of a removed provider extension is told. A notice that
//// showed while the extension is installed would stop a working profile,
//// and one that named no way on would leave the person with a dead profile.

import albedo/assembly/composition/removed
import gleam/option.{None, Some}
import gleam/string

pub fn a_profile_of_a_removed_extension_is_pointed_to_what_replaces_it_test() -> Nil {
  let assert Some(told) =
    removed.notice(["acp", "claude"], "gem", "antigravity")
  assert string.contains(told, "profile gem")
  assert string.contains(told, "`acp`")
  assert string.contains(told, "kept as they are")
}

pub fn an_installed_or_unknown_extension_gets_no_notice_test() -> Nil {
  assert removed.notice(["antigravity"], "gem", "antigravity") == None
  assert removed.notice(["acp"], "x", "claude") == None
  assert removed.notice([], "x", "never-shipped") == None
}

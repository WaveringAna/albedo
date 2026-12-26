//// A replacement keeps the destination whole and private, and a failed one
//// leaves it as it was with no temporary file behind. Bounded reads count
//// bytes, including partial UTF-8 and exact end-of-file boundaries. A
//// symbolic link reports itself rather than its target, and a file's revision
//// follows its size and modification time. Each runs against the real file
//// system, in a scratch directory the test removes.

import albedo_file
import albedo_file/info
import albedo_file/revision
import albedo_property
import albedo_protect
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn replacement_roundtrips_with_private_mode_test() -> Nil {
  use home <- scratch
  let path = home <> "/cache"
  assert albedo_file.read(path) == Error(Nil)
  assert albedo_file.read_optional(path) == Ok(None)
  assert albedo_file.write_private(path, <<"héllo\n":utf8>>) == Ok(Nil)
  assert albedo_file.read(path) == Ok(bit_array.from_string("héllo\n"))
  assert mode(path) == 0o600
  assert albedo_file.write_private(path, <<"replacement":utf8>>) == Ok(Nil)
  assert albedo_file.read(path) == Ok(bit_array.from_string("replacement"))
  assert mode(path) == 0o600
  assert albedo_file.write_private_durable(path, <<"durable":utf8>>) == Ok(Nil)
  assert albedo_file.read(path) == Ok(bit_array.from_string("durable"))
  assert mode(path) == 0o600
  assert list_dir(home) == Ok(["cache"])
}

pub fn failed_replacement_preserves_the_destination_test() -> Nil {
  use home <- scratch
  let destination = home <> "/cache"
  let assert True = make_dir(destination) == ok()
  let marker = destination <> "/existing"
  let assert True = write_file(marker, <<"preserved">>) == ok()
  let assert Error(albedo_file.WriteError(reason)) =
    albedo_file.write_private(destination, <<"replacement">>)
  assert albedo_file.read(marker) == Ok(<<"preserved">>)
  // A durable replacement that fails before its rename says nothing changed.
  let assert Error(albedo_file.NotReplaced(_)) =
    albedo_file.write_private_durable(destination, <<"replacement">>)
  assert albedo_file.read(marker) == Ok(<<"preserved">>)
  assert list_dir(home) == Ok(["cache"])
  // A message quotes the reason in the OS's words, as OTP gives them.
  assert albedo_file.describe(reason) != atom.to_string(reason)
  assert albedo_file.describe(atom.create("enoent"))
    == "no such file or directory"
}

/// A directory sync names the step that failed, which the journal reports.
pub fn a_directory_sync_names_the_failed_step_test() -> Nil {
  use home <- scratch
  assert albedo_file.sync_directory(home) == Ok(Nil)
  assert albedo_file.sync_directory(home <> "/missing")
    == Error(
      albedo_file.OpenFailed(albedo_file.WriteError(atom.create("enoent"))),
    )
  assert albedo_file.sync_parent(home <> "/missing/file")
    == Error(albedo_file.WriteError(atom.create("enoent")))
}

/// Linux's /proc opens as a directory but refuses a sync, so a failed sync
/// after a successful open is not reported as a failed open. Other systems
/// have no such directory to hand.
pub fn a_directory_that_opens_but_cannot_sync_names_the_sync_test() -> Nil {
  let #(_, name) = os_type()
  case atom.to_string(name) {
    "linux" -> {
      assert albedo_file.sync_directory("/proc")
        == Error(
          albedo_file.SyncFailed(albedo_file.WriteError(atom.create("einval"))),
        )
    }
    _ -> Nil
  }
}

pub fn bounded_reads_count_bytes_test() -> Nil {
  use home <- scratch
  let path = home <> "/bytes"
  assert albedo_file.write_private(path, <<"aéz":utf8>>) == Ok(Nil)
  assert albedo_file.read_prefix(path, 2) == Ok(<<97, 195>>)
  assert albedo_file.read_range(path, 1, 2) == Ok(<<195, 169>>)
  assert albedo_file.read_range(path, 3, 65_536) == Ok(<<"z">>)
  assert albedo_file.read_range(path, 4, 10) == Ok(<<>>)
  assert albedo_file.read_range(path, 100, 10) == Ok(<<>>)
  assert albedo_file.read_range(path, 0, 0) == Ok(<<>>)
  assert albedo_file.read_range(path, -1, 1) == Error(albedo_file.InvalidRange)
  assert albedo_file.read_range(path, 0, -1) == Error(albedo_file.InvalidRange)
  assert albedo_file.read_prefix(path <> "/missing", 10)
    == Error(albedo_file.Unavailable)
  assert albedo_file.read_prefix(home, 10) == Error(albedo_file.Unavailable)
}

pub fn a_link_reports_itself_and_a_revision_follows_the_file_test() -> Nil {
  use home <- scratch
  let file = albedo_file.join(home, "secret")
  let link = albedo_file.join(home, "link")
  let assert Error(info.Missing) = info.read_link(file)
  let assert True = write_file(file, <<"four">>) == ok()
  let assert True = make_symlink(file, link) == ok()
  let assert Ok(info.Info(kind: info.Regular, size: 4, ..)) =
    info.read_link(file)
  let assert Ok(info.Info(kind: info.Symlink, ..)) = info.read_link(link)
  let assert Ok(info.Info(kind: info.Regular, ..)) = info.read(link)
  let assert Ok(names) = info.list(home)
  assert list.sort(names, string.compare) == ["link", "secret"]
  let assert Ok(Nil) = revision.set_modified(file, 1_700_000_000)
  let assert Ok(revision.Regular(revision.Revision(4, 1_700_000_000))) =
    revision.read(link)
  let assert Ok(revision.NotRegular) = revision.read(home)
  let assert Error(Nil) = revision.read(albedo_file.join(home, "missing"))
  Nil
}

pub fn info_list_skips_non_utf8_and_maps_errors_test() -> Nil {
  use home <- scratch
  let home_bytes = bit_array.from_string(home)
  let raw_invalid = <<home_bytes:bits, "/", 0xFF, 0xFE>>
  let raw_mixed = <<home_bytes:bits, "/pre", 0xFF, "post">>
  // APFS refuses names that are not UTF-8, so macOS has none to skip.
  let stores_invalid = os_type().1 != atom.create("darwin")
  let wrote_invalid = write_raw_path(raw_invalid, <<"bad1">>) == ok()
  let wrote_mixed = write_raw_path(raw_mixed, <<"bad2">>) == ok()
  assert wrote_invalid == stores_invalid
  assert wrote_mixed == stores_invalid
  let plain = albedo_file.join(home, "plain.txt")
  let utf8_name = albedo_file.join(home, "café.txt")
  let kanji_name = albedo_file.join(home, "日本語.txt")
  let assert Ok(Nil) = albedo_file.write(plain, <<"ok">>)
  let assert Ok(Nil) = albedo_file.write(utf8_name, <<"café":utf8>>)
  let assert Ok(Nil) = albedo_file.write(kanji_name, <<"jp":utf8>>)
  let warnings = process.new_subject()
  let filter_id = atom.create("albedo_file_test_no_list_dir_warning")
  let _ =
    add_primary_filter(filter_id, #(
      fn(event, _state) {
        process.send(warnings, event)
        atom.create("stop")
      },
      filter_id,
    ))
  let listed =
    albedo_protect.finally(fn() { info.list(home) }, fn() {
      let _ = remove_primary_filter(filter_id)
      Nil
    })
  assert process.receive(warnings, 0) == Error(Nil)
  let assert Ok(names) = listed
  let sorted = ["café.txt", "plain.txt", "日本語.txt"]
  assert list.sort(names, string.compare) == sorted
  let strict = info.list_strict(home)
  case stores_invalid {
    True -> {
      assert strict == Error(info.Unreadable(atom.create("eilseq")))
    }
    False -> {
      assert result.map(strict, list.sort(_, string.compare)) == Ok(sorted)
    }
  }
  let clean_dir = albedo_file.join(home, "clean")
  assert albedo_file.make_directory(clean_dir) == Ok(Nil)
  assert albedo_file.write(albedo_file.join(clean_dir, "café.txt"), <<"ok">>)
    == Ok(Nil)
  assert info.list_strict(clean_dir) == Ok(["café.txt"])
  assert info.list(albedo_file.join(home, "missing")) == Error(info.Missing)
  assert info.list_strict(albedo_file.join(home, "missing"))
    == Error(info.Missing)
  assert info.list(plain) == Error(info.Unreadable(atom.create("enotdir")))
  assert info.list_strict(plain)
    == Error(info.Unreadable(atom.create("enotdir")))
}

pub fn file_and_directory_primitives_test() -> Nil {
  use home <- scratch
  assert albedo_file.join_all([]) == ""
  assert albedo_file.join_all([home, "a", "b.txt"]) == home <> "/a/b.txt"
  assert albedo_file.basename(home <> "/a/b.txt") == "b.txt"
  assert albedo_file.basename_without(home <> "/a/b.txt", ".txt") == "b"
  assert albedo_file.basename_without(home <> "/a/b.txt", ".md") == "b.txt"
  assert albedo_file.extension(home <> "/a/b.txt") == ".txt"
  assert albedo_file.extension(home <> "/a/plain") == ""
  assert albedo_file.rootname(home <> "/a/b.txt") == home <> "/a/b"
  assert albedo_file.rootname_without(home <> "/a/b.state.orig", ".state.orig")
    == home <> "/a/b"
  assert albedo_file.rootname_without(home <> "/a/b.txt", ".md")
    == home <> "/a/b.txt"
  assert albedo_file.split("a/b/c") == ["a", "b", "c"]
  assert albedo_file.absolute_from("rel/file", home) == home <> "/rel/file"
  assert albedo_file.absolute_from("/abs/file", home) == "/abs/file"
  assert albedo_file.is_absolute(home) == True
  assert albedo_file.is_absolute("rel/path") == False
  assert albedo_file.is_relative("rel/path") == True
  assert albedo_file.is_relative(home) == False

  let nested = albedo_file.join_all([home, "one", "two"])
  assert albedo_file.ensure_directory(nested) == Ok(Nil)
  assert albedo_file.is_directory(nested) == True
  assert albedo_file.is_file(nested) == True

  let exclusive = albedo_file.join(home, "exclusive")
  assert albedo_file.make_directory(exclusive) == Ok(Nil)
  assert albedo_file.make_directory(exclusive)
    == Error(albedo_file.WriteError(atom.create("eexist")))

  let made_parent = albedo_file.join_all([home, "parent", "child", "file.txt"])
  assert albedo_file.make_parent(made_parent) == Ok(Nil)
  assert albedo_file.is_directory(albedo_file.dirname(made_parent)) == True

  assert albedo_file.write(made_parent, <<"hello">>) == Ok(Nil)
  assert albedo_file.append(made_parent, <<" world">>) == Ok(Nil)
  assert albedo_file.read_detailed(made_parent) == Ok(<<"hello world">>)
  assert albedo_file.write_synced(made_parent, <<"synced">>) == Ok(Nil)
  assert albedo_file.read_detailed(made_parent) == Ok(<<"synced">>)
  assert albedo_file.write(made_parent, <<"reset">>) == Ok(Nil)
  assert albedo_file.read_detailed(made_parent) == Ok(<<"reset">>)
  let exclusive_file = albedo_file.join(home, "exclusive.dat")
  assert albedo_file.create_exclusive(exclusive_file, <<"first">>) == Ok(Nil)
  assert albedo_file.create_exclusive(exclusive_file, <<"second">>)
    == Error(albedo_file.WriteError(atom.create("eexist")))
  assert albedo_file.read_detailed(exclusive_file) == Ok(<<"first">>)
  assert albedo_file.remove(exclusive_file) == Ok(Nil)
  assert albedo_file.remove(exclusive_file)
    == Error(albedo_file.WriteError(atom.create("enoent")))
  assert albedo_file.read_detailed(albedo_file.join(home, "missing"))
    == Error(info.Missing)
  assert albedo_file.read_detailed(nested)
    == Error(info.Unreadable(atom.create("eisdir")))

  assert albedo_file.change_mode(made_parent, 0o640) == Ok(Nil)
  assert mode(made_parent) == 0o640

  let copied = albedo_file.join(home, "copied.txt")
  assert albedo_file.copy(made_parent, copied) == Ok(Nil)
  assert albedo_file.read_detailed(copied) == Ok(<<"reset">>)
  assert albedo_file.copy(albedo_file.join(home, "nope"), copied)
    == Error(albedo_file.WriteError(atom.create("enoent")))

  let moved = albedo_file.join(home, "moved.txt")
  assert albedo_file.move(copied, moved) == Ok(Nil)
  assert albedo_file.read_detailed(copied) == Error(info.Missing)
  assert albedo_file.read_detailed(moved) == Ok(<<"reset">>)

  let hard_link = albedo_file.join(home, "hard_link.txt")
  assert albedo_file.make_link(moved, hard_link) == Ok(Nil)
  assert albedo_file.make_link(moved, hard_link)
    == Error(albedo_file.WriteError(atom.create("eexist")))
  assert albedo_file.read_detailed(hard_link) == Ok(<<"reset">>)
  let assert Ok(moved_info) = info.read(moved)
  let assert Ok(hard_info) = info.read(hard_link)
  assert moved_info.inode == hard_info.inode
  assert moved_info.uid == hard_info.uid

  let utf8_link = albedo_file.join(home, "utf8_link")
  assert albedo_file.make_symlink("café/target", utf8_link) == Ok(Nil)
  assert albedo_file.read_link(utf8_link) == Ok("café/target")
  assert albedo_file.read_link_bytes(utf8_link) == Ok(<<"café/target":utf8>>)
  let raw_link = albedo_file.join(home, "raw_link")
  let assert True = make_symlink_raw(<<"bad", 0xFF>>, raw_link) == ok()
  assert albedo_file.read_link(raw_link)
    == Error(info.Unreadable(atom.create("eilseq")))
  assert albedo_file.read_link_bytes(raw_link) == Ok(<<"bad", 0xFF>>)
  assert albedo_file.read_link(moved)
    == Error(info.Unreadable(atom.create("einval")))
  assert albedo_file.read_link(albedo_file.join(home, "missing"))
    == Error(info.Missing)

  let empty_dir = albedo_file.join(home, "empty_dir")
  assert albedo_file.make_directory(empty_dir) == Ok(Nil)
  assert albedo_file.delete_directory(empty_dir) == Ok(Nil)
  assert albedo_file.delete_directory(empty_dir)
    == Error(albedo_file.WriteError(atom.create("enoent")))
  assert albedo_file.delete_directory(albedo_file.join(home, "one"))
    == Error(albedo_file.WriteError(atom.create("eexist")))
    || albedo_file.delete_directory(albedo_file.join(home, "one"))
    == Error(albedo_file.WriteError(atom.create("enotempty")))

  assert albedo_file.delete_tree(albedo_file.join(home, "one")) == Ok(Nil)
  assert albedo_file.is_directory(nested) == False
  assert albedo_file.delete_tree(albedo_file.join(home, "one"))
    == Error(albedo_file.WriteError(atom.create("enoent")))
}

pub fn canonicalize_resolves_links_and_errors_test() -> Nil {
  use home <- scratch
  let assert Ok(canon_home) = albedo_file.canonicalize(home)
  assert albedo_file.canonicalize("/") == Ok("/")
  assert albedo_file.canonicalize("") == Error(info.Missing)
  assert albedo_file.canonicalize(home <> "/a\u{0}b")
    == Error(info.Unreadable(atom.create("einval")))
  assert albedo_file.canonicalize(home <> "/missing") == Error(info.Missing)

  let dir = albedo_file.join(home, "dir")
  let sub = albedo_file.join(dir, "sub")
  let file = albedo_file.join(sub, "file.txt")
  assert albedo_file.ensure_directory(sub) == Ok(Nil)
  assert albedo_file.write(file, <<"data">>) == Ok(Nil)

  let dir_link = albedo_file.join(home, "dir_link")
  let assert True = make_symlink("dir/sub", dir_link) == ok()
  let file_link = albedo_file.join(home, "file_link")
  let assert True = make_symlink(dir_link <> "/file.txt", file_link) == ok()

  assert albedo_file.canonicalize(dir_link <> "/../sub/./file.txt")
    == Ok(albedo_file.join_all([canon_home, "dir", "sub", "file.txt"]))
  assert albedo_file.canonicalize(file_link)
    == Ok(albedo_file.join_all([canon_home, "dir", "sub", "file.txt"]))
  assert albedo_file.canonicalize(file <> "/child")
    == Error(info.Unreadable(atom.create("enotdir")))
  assert albedo_file.canonicalize(file <> "/..")
    == Error(info.Unreadable(atom.create("enotdir")))
  assert albedo_file.canonicalize(file <> "/")
    == Error(info.Unreadable(atom.create("enotdir")))

  let hop40 = make_symlink_chain(home, "c40", file, 40)
  assert albedo_file.canonicalize(hop40)
    == Ok(albedo_file.join_all([canon_home, "dir", "sub", "file.txt"]))
  let hop41 = make_symlink_chain(home, "c41", file, 41)
  assert albedo_file.canonicalize(hop41)
    == Error(info.Unreadable(atom.create("eloop")))
}

pub fn read_within_contract_and_hop_boundary_test() -> Nil {
  use home <- scratch
  let root = albedo_file.join(home, "root")
  let sub = albedo_file.join(root, "sub")
  let outside = albedo_file.join(home, "outside")
  let root2 = albedo_file.join(home, "root2")
  assert albedo_file.ensure_directory(sub) == Ok(Nil)
  assert albedo_file.ensure_directory(outside) == Ok(Nil)
  assert albedo_file.ensure_directory(root2) == Ok(Nil)

  let file = albedo_file.join(root, "file.txt")
  let empty = albedo_file.join(root, "empty.txt")
  let outside_secret = albedo_file.join(outside, "secret.txt")
  let sibling_secret = albedo_file.join(root2, "secret.txt")
  assert albedo_file.write(file, <<"hello">>) == Ok(Nil)
  assert albedo_file.write(empty, <<>>) == Ok(Nil)
  assert albedo_file.write(outside_secret, <<"secret">>) == Ok(Nil)
  assert albedo_file.write(sibling_secret, <<"sibling">>) == Ok(Nil)

  // Valid relative paths and internal symlinks
  assert albedo_file.read_within(root, "file.txt", 5) == Ok(<<"hello">>)
  assert albedo_file.read_within(root, "file.txt", 4)
    == Error(albedo_file.TooLarge)
  assert albedo_file.read_within(root, "empty.txt", 0) == Ok(<<>>)
  assert albedo_file.read_within(root, "file.txt", 0)
    == Error(albedo_file.TooLarge)
  assert albedo_file.read_within(root, "sub/../file.txt", 10) == Ok(<<"hello">>)

  let rel_in = albedo_file.join(sub, "rel_in")
  let assert True = make_symlink("../file.txt", rel_in) == ok()
  assert albedo_file.read_within(root, "sub/rel_in", 10) == Ok(<<"hello">>)

  // Parent escapes and absolute paths
  assert albedo_file.read_within(root, "../outside/secret.txt", 10)
    == Error(albedo_file.OutsideRoot)
  assert albedo_file.read_within(root, "../root2/secret.txt", 10)
    == Error(albedo_file.OutsideRoot)
  assert albedo_file.read_within(root, file, 10)
    == Error(albedo_file.OutsideRoot)

  // Leaf and intermediate symlinks outside root
  let leaf_out_rel = albedo_file.join(root, "leaf_out_rel")
  let leaf_out_abs = albedo_file.join(root, "leaf_out_abs")
  let dir_out = albedo_file.join(root, "dir_out")
  let assert True = make_symlink("../outside/secret.txt", leaf_out_rel) == ok()
  assert albedo_file.read_within(root, "leaf_out_rel", 10)
    == Error(albedo_file.OutsideRoot)
  let assert True = make_symlink(outside_secret, leaf_out_abs) == ok()
  assert albedo_file.read_within(root, "leaf_out_abs", 10)
    == Error(albedo_file.OutsideRoot)
  let assert True = make_symlink(outside, dir_out) == ok()
  assert albedo_file.read_within(root, "dir_out/secret.txt", 10)
    == Error(albedo_file.OutsideRoot)

  // Out-and-back relative and absolute symlinks
  let back = albedo_file.join(outside, "back")
  let hop = albedo_file.join(root, "hop")
  let abs_hop = albedo_file.join(root, "abs_hop")
  let assert True = make_symlink(root, back) == ok()
  let assert True = make_symlink("../outside/back", hop) == ok()
  let assert True = make_symlink(back, abs_hop) == ok()
  assert albedo_file.read_within(root, "hop/file.txt", 10)
    == Error(albedo_file.OutsideRoot)
  assert albedo_file.read_within(root, "abs_hop/file.txt", 10)
    == Error(albedo_file.OutsideRoot)

  // Symlink cycles and hop boundary
  let cyc_a = albedo_file.join(root, "cyc_a")
  let cyc_b = albedo_file.join(root, "cyc_b")
  let assert True = make_symlink("cyc_b", cyc_a) == ok()
  let assert True = make_symlink("cyc_a", cyc_b) == ok()
  assert albedo_file.read_within(root, "cyc_a", 10)
    == Error(albedo_file.Unreadable(atom.create("eloop")))
  let hop40 = make_symlink_chain(root, "r40", "file.txt", 40)
  assert albedo_file.read_within(root, albedo_file.basename(hop40), 10)
    == Ok(<<"hello">>)
  let hop41 = make_symlink_chain(root, "r41", "file.txt", 41)
  assert albedo_file.read_within(root, albedo_file.basename(hop41), 10)
    == Error(albedo_file.Unreadable(atom.create("eloop")))

  // Directories, missing paths, invalid limits, null bytes, enotdir
  assert albedo_file.read_within(root, "sub", 10)
    == Error(albedo_file.NotRegular)
  assert albedo_file.read_within(root, ".", 10) == Error(albedo_file.NotRegular)
  assert albedo_file.read_within(root, "", 10) == Error(albedo_file.NotRegular)
  assert albedo_file.read_within(root, "missing.txt", 10)
    == Error(albedo_file.Missing)
  assert albedo_file.read_within(root, "file.txt/sub", 10)
    == Error(albedo_file.Unreadable(atom.create("enotdir")))
  assert albedo_file.read_within(root, "file\u{0}name", 10)
    == Error(albedo_file.Unreadable(atom.create("einval")))
  assert albedo_file.read_within(root, "file.txt", -1)
    == Error(albedo_file.Unreadable(atom.create("einval")))
  assert albedo_file.read_within(file, "anything", 10)
    == Error(albedo_file.NotRegular)
  assert albedo_file.read_within(albedo_file.join(home, "nope"), "a", 10)
    == Error(albedo_file.Missing)
}

type Op {
  MkDir(parent: List(String), name: String)
  Write(parent: List(String), name: String, bytes: BitArray)
  RelLink(parent: List(String), name: String, target: List(String))
  AbsLink(parent: List(String), name: String, target: AbsTarget)
}

type AbsTarget {
  AbsRoot(parts: List(String))
  AbsViaRootLink(parts: List(String))
  AbsOutside
  AbsSibling
  AbsOutBack
}

type Query {
  RelQuery(parts: List(String), trailing_slash: Bool)
  EscapeQuery(sibling: Bool)
  AbsQuery(inside: Bool)
  EmptyQuery
  NullQuery
}

type Scenario {
  Scenario(ops: List(Op), root_via_link: Bool, limit: Int, query: Query)
}

type VNode {
  VDir
  VFile(bytes: BitArray)
  VRelSym(target: List(String))
  VAbsSym(target: List(String))
}

pub fn read_within_matches_containment_model_test() -> Nil {
  use scenario <- albedo_property.run(100, scenario_generator())
  use home <- scratch
  let root = albedo_file.join(home, "root")
  let root_link = albedo_file.join(home, "root_link")
  let outside = albedo_file.join(home, "outside")
  let root2 = albedo_file.join(home, "root2")
  assert albedo_file.ensure_directory(root) == Ok(Nil)
  assert albedo_file.ensure_directory(outside) == Ok(Nil)
  assert albedo_file.ensure_directory(root2) == Ok(Nil)
  let assert True = make_symlink("root", root_link) == ok()
  assert albedo_file.write(albedo_file.join(outside, "secret.txt"), <<"out">>)
    == Ok(Nil)
  assert albedo_file.write(albedo_file.join(root2, "secret.txt"), <<"sib">>)
    == Ok(Nil)
  let assert True =
    make_symlink("../root", albedo_file.join(outside, "back")) == ok()

  let initial_vfs =
    dict.from_list([
      #(["outside"], VDir),
      #(["outside", "secret.txt"], VFile(<<"out">>)),
      #(["outside", "back"], VRelSym(["..", "root"])),
      #(["root2"], VDir),
      #(["root2", "secret.txt"], VFile(<<"sib">>)),
      #(["root"], VDir),
      #(["root_link"], VRelSym(["root"])),
    ])

  let vfs =
    list.fold(scenario.ops, initial_vfs, fn(model, op) {
      apply_op(home, model, op)
    })

  let chosen_root = case scenario.root_via_link {
    True -> root_link
    False -> root
  }
  let query_path = case scenario.query {
    EmptyQuery -> ""
    NullQuery -> "a\u{0}b"
    AbsQuery(True) -> albedo_file.join(root, "a")
    AbsQuery(False) -> albedo_file.join(outside, "secret.txt")
    EscapeQuery(False) -> "../outside/secret.txt"
    EscapeQuery(True) -> "../root2/secret.txt"
    RelQuery(parts, trailing_slash) -> {
      let joined = string.join(parts, "/")
      case trailing_slash {
        True -> joined <> "/"
        False -> joined
      }
    }
  }

  let actual = albedo_file.read_within(chosen_root, query_path, scenario.limit)
  let expected = model_read_within(vfs, scenario.query, scenario.limit)
  assert actual == expected
}

/// A writer racing `read_within`: the component it swaps for a symbolic link
/// to a mirror outside the root, the window it swaps in, and whether it swaps
/// the original back once the file is open.
type Race {
  Race(
    depth: Int,
    swapped: Option(Int),
    window: Window,
    restore_after_open: Bool,
  )
}

/// When a component is swapped for a link.
type Window {
  /// After the first walk, before it looks at the file it found. That look
  /// then records the mirror's file, which the open matches, so only the
  /// second walk can refuse it.
  AfterWalk
  /// After the first check, before the open.
  BeforeOpen
}

/// The include sits `depth` directories down (`d0/d1/.../file.txt`) in the
/// root and in a mirror outside it. Swapping component `level` (`depth` is the
/// file itself) for a link into the mirror after the first walk or between the
/// check and the open must never read the mirror's bytes, whether or not the
/// swap is undone before the second check.
pub fn read_within_refuses_a_swap_between_check_and_open_test() -> Nil {
  let race_gen =
    qcheck.bounded_int(0, 3)
    |> qcheck.bind(fn(depth) {
      qcheck.map3(
        qcheck.option_from(qcheck.bounded_int(0, depth)),
        qcheck.from_generators(qcheck.return(AfterWalk), [
          qcheck.return(BeforeOpen),
        ]),
        qcheck.bool(),
        fn(swapped, window, restore) { Race(depth, swapped, window, restore) },
      )
    })
  use race <- albedo_property.run(80, race_gen)
  use home <- scratch
  let root = albedo_file.join(home, "root")
  let mirror = albedo_file.join(home, "mirror")
  let dirs = list.map(range(0, race.depth), fn(n) { "d" <> int.to_string(n) })
  let parts = list.append(dirs, ["file.txt"])
  let at = fn(base, count) {
    albedo_file.join_all([base, ..list.take(parts, count)])
  }
  assert albedo_file.ensure_directory(at(root, race.depth)) == Ok(Nil)
  assert albedo_file.ensure_directory(at(mirror, race.depth)) == Ok(Nil)
  assert albedo_file.write(at(root, race.depth + 1), <<"inside">>) == Ok(Nil)
  assert albedo_file.write(at(mirror, race.depth + 1), <<"outside">>) == Ok(Nil)

  let #(after_walk, before_open, after_open) =
    race_hooks(race, root, mirror, at)
  let read =
    albedo_file.read_within_racing(
      root,
      string.join(parts, "/"),
      100,
      10_000,
      after_walk,
      before_open,
      after_open,
    )
  let expected = case race.swapped {
    None -> Ok(<<"inside">>)
    Some(_) -> Error(albedo_file.OutsideRoot)
  }
  assert read == expected
}

fn race_hooks(
  race: Race,
  root: String,
  mirror: String,
  at: fn(String, Int) -> String,
) -> #(fn() -> Nil, fn() -> Nil, fn() -> Nil) {
  let #(swap, restore) = case race.swapped {
    None -> #(no_swap, no_swap)
    Some(level) -> {
      let victim = at(root, level + 1)
      let moved = victim <> ".moved"
      #(
        fn() {
          assert albedo_file.move(victim, moved) == Ok(Nil)
          let assert True = make_symlink(at(mirror, level + 1), victim) == ok()
          Nil
        },
        fn() {
          albedo_file.delete(victim)
          assert albedo_file.move(moved, victim) == Ok(Nil)
        },
      )
    }
  }
  let after_open = case race.restore_after_open {
    True -> restore
    False -> no_swap
  }
  let #(after_walk, before_open) = case race.window {
    AfterWalk -> #(swap, no_swap)
    BeforeOpen -> #(no_swap, swap)
  }
  #(after_walk, before_open, after_open)
}

fn no_swap() -> Nil {
  Nil
}

fn range(from: Int, to: Int) -> List(Int) {
  case from >= to {
    True -> []
    False -> [from, ..range(from + 1, to)]
  }
}

fn scenario_generator() -> qcheck.Generator(Scenario) {
  let name_gen =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b"),
      qcheck.return("c"),
      qcheck.return("l1"),
      qcheck.return("l2"),
    ])
  let parent_gen =
    qcheck.from_generators(qcheck.return([]), [
      qcheck.return(["a"]),
      qcheck.return(["b"]),
      qcheck.return(["a", "b"]),
    ])
  let payload_gen =
    qcheck.map(qcheck.bounded_int(0, 16), fn(len) {
      copy_bytes(<<"0123456789abcdef">>, len)
    })
  let rel_target_gen =
    qcheck.from_generators(qcheck.return(["a"]), [
      qcheck.return(["b"]),
      qcheck.return(["c"]),
      qcheck.return(["..", "a"]),
      qcheck.return(["..", "b"]),
      qcheck.return(["a", "b"]),
      qcheck.return(["l1"]),
      qcheck.return(["l2"]),
      qcheck.return(["..", "outside", "secret.txt"]),
      qcheck.return(["..", "..", "outside", "secret.txt"]),
      qcheck.return(["..", "outside", "back"]),
      qcheck.return(["..", "..", "outside", "back"]),
      qcheck.return(["..", "root2", "secret.txt"]),
    ])
  let abs_target_gen =
    qcheck.from_generators(qcheck.return(AbsRoot(["a"])), [
      qcheck.return(AbsRoot(["a", "b"])),
      qcheck.return(AbsViaRootLink(["a"])),
      qcheck.return(AbsOutside),
      qcheck.return(AbsSibling),
      qcheck.return(AbsOutBack),
    ])

  let op_gen =
    albedo_property.sequence(
      [
        #(
          3,
          qcheck.map(qcheck.tuple2(parent_gen, name_gen), fn(p) {
            MkDir(p.0, p.1)
          }),
        ),
        #(
          5,
          qcheck.map(qcheck.tuple3(parent_gen, name_gen, payload_gen), fn(p) {
            Write(p.0, p.1, p.2)
          }),
        ),
        #(
          4,
          qcheck.map(qcheck.tuple3(parent_gen, name_gen, rel_target_gen), fn(p) {
            RelLink(p.0, p.1, p.2)
          }),
        ),
        #(
          3,
          qcheck.map(qcheck.tuple3(parent_gen, name_gen, abs_target_gen), fn(p) {
            AbsLink(p.0, p.1, p.2)
          }),
        ),
      ],
      8,
      20,
    )

  let segment_gen =
    qcheck.from_generators(name_gen, [
      qcheck.return("."),
      qcheck.return(".."),
      qcheck.return("secret.txt"),
    ])
  let rel_query_gen =
    qcheck.map(
      qcheck.tuple2(
        qcheck.generic_list(segment_gen, qcheck.bounded_int(1, 4)),
        qcheck.bool(),
      ),
      fn(p) { RelQuery(p.0, p.1) },
    )
  let query_gen =
    qcheck.from_weighted_generators(#(7, rel_query_gen), [
      #(1, qcheck.map(qcheck.bool(), EscapeQuery)),
      #(1, qcheck.map(qcheck.bool(), AbsQuery)),
      #(
        1,
        qcheck.from_generators(qcheck.return(EmptyQuery), [
          qcheck.return(NullQuery),
        ]),
      ),
    ])
  let limit_gen =
    qcheck.from_generators(qcheck.return(-1), [
      qcheck.return(0),
      qcheck.return(1),
      qcheck.return(4),
      qcheck.return(8),
      qcheck.return(16),
      qcheck.return(32),
    ])

  use ops <- qcheck.bind(op_gen)
  use root_via_link <- qcheck.bind(qcheck.bool())
  use limit <- qcheck.bind(limit_gen)
  use query <- qcheck.map(query_gen)
  Scenario(ops:, root_via_link:, limit:, query:)
}

fn copy_bytes(source: BitArray, count: Int) -> BitArray {
  let assert Ok(slice) = bit_array.slice(source, 0, count)
  slice
}

fn apply_op(
  home: String,
  vfs: Dict(List(String), VNode),
  op: Op,
) -> Dict(List(String), VNode) {
  let #(parent, name) = case op {
    MkDir(p, n) | Write(p, n, _) | RelLink(p, n, _) | AbsLink(p, n, _) -> #(
      p,
      n,
    )
  }
  let v_parent = ["root", ..parent]
  let v_path = list.append(v_parent, [name])
  let fs_path = albedo_file.join_all([home, ..v_path])
  case dict.get(vfs, v_parent), dict.get(vfs, v_path), op {
    Ok(VDir), Error(Nil), MkDir(_, _) -> {
      assert albedo_file.make_directory(fs_path) == Ok(Nil)
      dict.insert(vfs, v_path, VDir)
    }
    Ok(VDir), Error(Nil), Write(_, _, bytes)
    | Ok(VDir), Ok(VFile(_)), Write(_, _, bytes)
    -> {
      assert albedo_file.write(fs_path, bytes) == Ok(Nil)
      dict.insert(vfs, v_path, VFile(bytes))
    }
    Ok(VDir), Error(Nil), RelLink(_, _, target) -> {
      let target_str = string.join(target, "/")
      let assert True = make_symlink(target_str, fs_path) == ok()
      dict.insert(vfs, v_path, VRelSym(target))
    }
    Ok(VDir), Error(Nil), AbsLink(_, _, abs_target) -> {
      let #(v_target, fs_target) = case abs_target {
        AbsRoot(parts) -> #(
          ["root", ..parts],
          albedo_file.join_all([home, "root", ..parts]),
        )
        AbsViaRootLink(parts) -> #(
          ["root_link", ..parts],
          albedo_file.join_all([home, "root_link", ..parts]),
        )
        AbsOutside -> #(
          ["outside", "secret.txt"],
          albedo_file.join_all([home, "outside", "secret.txt"]),
        )
        AbsSibling -> #(
          ["root2", "secret.txt"],
          albedo_file.join_all([home, "root2", "secret.txt"]),
        )
        AbsOutBack -> #(
          ["outside", "back"],
          albedo_file.join_all([home, "outside", "back"]),
        )
      }
      let assert True = make_symlink(fs_target, fs_path) == ok()
      dict.insert(vfs, v_path, VAbsSym(v_target))
    }
    _, _, _ -> vfs
  }
}

fn model_read_within(
  vfs: Dict(List(String), VNode),
  query: Query,
  limit: Int,
) -> Result(BitArray, albedo_file.ContainedError) {
  case limit < 0 {
    True -> Error(albedo_file.Unreadable(atom.create("einval")))
    False ->
      case query {
        EmptyQuery -> Error(albedo_file.NotRegular)
        NullQuery -> Error(albedo_file.Unreadable(atom.create("einval")))
        AbsQuery(_) -> Error(albedo_file.OutsideRoot)
        EscapeQuery(_) -> Error(albedo_file.OutsideRoot)
        RelQuery(parts, trailing_slash) -> {
          let walk_parts = case trailing_slash {
            True -> list.append(parts, ["."])
            False -> parts
          }
          use bytes <- result.try(model_walk(vfs, ["root"], walk_parts, 40))
          case bit_array.byte_size(bytes) > limit {
            True -> Error(albedo_file.TooLarge)
            False -> Ok(bytes)
          }
        }
      }
  }
}

fn model_walk(
  vfs: Dict(List(String), VNode),
  current: List(String),
  parts: List(String),
  hops: Int,
) -> Result(BitArray, albedo_file.ContainedError) {
  case parts {
    [] -> Error(albedo_file.NotRegular)
    ["", ..rest] | [".", ..rest] -> model_walk(vfs, current, rest, hops)
    ["..", ..rest] ->
      case current == ["root"] {
        True -> Error(albedo_file.OutsideRoot)
        False -> model_walk(vfs, drop_last(current), rest, hops)
      }
    [name, ..rest] ->
      model_walk_entry(vfs, current, list.append(current, [name]), rest, hops)
  }
}

fn model_walk_entry(
  vfs: Dict(List(String), VNode),
  current: List(String),
  candidate: List(String),
  rest: List(String),
  hops: Int,
) -> Result(BitArray, albedo_file.ContainedError) {
  case dict.get(vfs, candidate) {
    Error(Nil) -> Error(albedo_file.Missing)
    Ok(VDir) ->
      case rest {
        [] -> Error(albedo_file.NotRegular)
        _ -> model_walk(vfs, candidate, rest, hops)
      }
    Ok(VFile(bytes)) ->
      case rest {
        [] -> Ok(bytes)
        _ -> Error(albedo_file.Unreadable(atom.create("enotdir")))
      }
    Ok(VRelSym(target)) ->
      follow_hop(hops, fn(next_hops) {
        model_walk(vfs, current, list.append(target, rest), next_hops)
      })
    Ok(VAbsSym(target)) ->
      follow_hop(hops, fn(next_hops) {
        model_abs_to_root(vfs, [], target, rest, next_hops)
      })
  }
}

fn model_abs_to_root(
  vfs: Dict(List(String), VNode),
  current: List(String),
  target_parts: List(String),
  after_parts: List(String),
  hops: Int,
) -> Result(BitArray, albedo_file.ContainedError) {
  case current == ["root"] {
    True ->
      model_walk(vfs, ["root"], list.append(target_parts, after_parts), hops)
    False ->
      case target_parts {
        [] -> Error(albedo_file.OutsideRoot)
        ["", ..rest] | [".", ..rest] ->
          model_abs_to_root(vfs, current, rest, after_parts, hops)
        ["..", ..rest] ->
          model_abs_to_root(
            vfs,
            case current {
              [] -> []
              _ -> drop_last(current)
            },
            rest,
            after_parts,
            hops,
          )
        [name, ..rest] ->
          model_abs_entry(
            vfs,
            current,
            list.append(current, [name]),
            rest,
            after_parts,
            hops,
          )
      }
  }
}

fn model_abs_entry(
  vfs: Dict(List(String), VNode),
  current: List(String),
  candidate: List(String),
  rest: List(String),
  after_parts: List(String),
  hops: Int,
) -> Result(BitArray, albedo_file.ContainedError) {
  case dict.get(vfs, candidate) {
    Error(Nil) | Ok(VFile(_)) -> Error(albedo_file.OutsideRoot)
    Ok(VDir) ->
      case candidate == ["root"] {
        True -> model_abs_to_root(vfs, ["root"], rest, after_parts, hops)
        False -> Error(albedo_file.OutsideRoot)
      }
    Ok(VRelSym(target)) ->
      follow_hop(hops, fn(next_hops) {
        model_abs_to_root(
          vfs,
          current,
          list.append(target, rest),
          after_parts,
          next_hops,
        )
      })
    Ok(VAbsSym(target)) ->
      follow_hop(hops, fn(next_hops) {
        model_abs_to_root(
          vfs,
          [],
          list.append(target, rest),
          after_parts,
          next_hops,
        )
      })
  }
}

fn follow_hop(
  hops: Int,
  next: fn(Int) -> Result(BitArray, albedo_file.ContainedError),
) -> Result(BitArray, albedo_file.ContainedError) {
  case hops <= 0 {
    True -> Error(albedo_file.Unreadable(atom.create("eloop")))
    False -> next(hops - 1)
  }
}

fn drop_last(parts: List(String)) -> List(String) {
  list.take(parts, list.length(parts) - 1)
}

fn make_symlink_chain(
  dir: String,
  prefix: String,
  final_target: String,
  count: Int,
) -> String {
  case count {
    0 -> final_target
    _ -> {
      let next_target = make_symlink_chain(dir, prefix, final_target, count - 1)
      let link = albedo_file.join(dir, prefix <> "_" <> int.to_string(count))
      let assert True = make_symlink(next_target, link) == ok()
      link
    }
  }
}

/// Runs `run` in a fresh directory under /tmp and removes it afterwards.
fn scratch(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-file-test-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == ok()
  // /tmp is itself a link on macOS, which would add a hop to every path.
  let assert Ok(home) = albedo_file.canonicalize(home)
  albedo_protect.finally(fn() { run(home) }, fn() {
    let _ = del_dir_r(home)
    Nil
  })
}

/// The permission bits of `path`, field 7 of OTP's `#file_info{}` record.
fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "write_file")
fn write_raw_path(path: BitArray, bytes: BitArray) -> Dynamic

@external(erlang, "os", "type")
fn os_type() -> #(Atom, Atom)

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink_raw(target: BitArray, link: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

/// The names in a directory.
fn list_dir(path: String) -> Result(List(String), Nil) {
  case file_list_dir(path) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "file", "list_dir")
fn file_list_dir(path: String) -> Result(List(Charlist), Dynamic)

@external(erlang, "os", "getpid")
fn os_getpid() -> Charlist

@external(erlang, "logger", "add_primary_filter")
fn add_primary_filter(
  id: Atom,
  filter: #(fn(Dynamic, Atom) -> Atom, Atom),
) -> Dynamic

@external(erlang, "logger", "remove_primary_filter")
fn remove_primary_filter(id: Atom) -> Dynamic

/// A FIFO found before or during open is refused without a writer.
pub fn read_within_does_not_hang_on_a_swapped_in_fifo_test() -> Nil {
  use window <- list.each([AfterWalk, BeforeOpen])
  use home <- scratch
  let file = albedo_file.join(home, "file.txt")
  assert albedo_file.write(file, <<"inside">>) == Ok(Nil)
  let swap = fn() {
    albedo_file.delete(file)
    let _ = os_cmd(charlist.from_string("mkfifo '" <> file <> "'"))
    Nil
  }
  let #(after_walk, before_open) = case window {
    AfterWalk -> #(swap, fn() { Nil })
    BeforeOpen -> #(fn() { Nil }, swap)
  }
  assert albedo_file.read_within_racing(
      home,
      "file.txt",
      100,
      2000,
      after_walk,
      before_open,
      fn() { Nil },
    )
    == Error(albedo_file.NotRegular)
}

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

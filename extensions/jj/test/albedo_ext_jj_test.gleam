//// Property and unit checks for `albedo_ext_jj` against a scripted runner
//// and workspace directories laid out as jj lays them out, for what a real
//// jj cannot be made to do on demand:
//// - global flags (`--ignore-working-copy` on reads, `quiet` flags first)
//// - `--name=...`, `--revision=...`, and `--` argument separation
//// - one listing for every workspace's raw name and root, and an older jj's
////   fallback
//// - zero `workspace update-stale` retries
//// - the workspace name a working copy's `checkout` message records
//// - removal refusing a directory that is not the named workspace of this
////   repository, even with force, and failing closed when it cannot tell
//// - a jj too old to verify a clean checkout, and a store that is not git,
////   whose files `jj file show` checks
//// - a store pointer resolved as jj resolves it, a forget bound to the root
////   it checked, a creation undone only for the checkout it made, and
////   output, roots, or names this side cannot read refusing.
//// `apps/albedo/test/albedo/workspace/worktree_vcs_test.gleam` runs real jj
//// for renames, replaced directories, execute bits, symbolic links, special
//// files, and `.git` entries.

import albedo_ext_jj/extension
import albedo_property
import albedo_sdk/local_command
import albedo_sdk/renderer
import albedo_sdk/worktree
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

const reads = [
  "--ignore-working-copy",
  "--no-pager",
  "--color=never",
  "--config",
  "signing.behavior=drop",
]

const writes = [
  "--no-pager",
  "--color=never",
  "--config",
  "signing.behavior=drop",
]

/// Names and roots jj prints raw: spaces, a colon, a tab, and a trailing
/// space, which a quoted or trimmed reading would change.
fn name() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return(" "),
      qcheck.return("é"),
      qcheck.return("-"),
      qcheck.return(": "),
      qcheck.return("\t"),
      qcheck.return("default"),
      qcheck.return("x"),
    ])
  use pieces <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 4)))
  "w" <> string.concat(pieces)
}

/// Workspaces with distinct names, each with its root recorded or not.
fn workspaces() -> Generator(List(#(String, String, Bool))) {
  use names <- qcheck.bind(qcheck.generic_list(name(), qcheck.bounded_int(0, 5)))
  use recorded <- qcheck.map(qcheck.fixed_length_list_from(qcheck.bool(), 6))
  list.unique(names)
  |> list.index_map(fn(name, index) {
    let change = string.slice("kxyzmnop" <> string.inspect(index), 0, 8)
    let has_root =
      list.drop(recorded, index) |> list.first |> result.unwrap(True)
    #(name, change, has_root)
  })
}

/// The template a `workspace list` asked for, if the command is one.
fn listing_template(command: local_command.Command) -> Option(String) {
  case list.split(command.args, list.length(reads)) {
    #(flags, ["workspace", "list", "-T", template]) if flags == reads ->
      Some(template)
    _ -> None
  }
}

/// What jj prints for `workspaces`: each field ended by NUL, an unrecorded
/// root empty, and no root at all from a jj that has no `root` keyword.
fn printed(workspaces: List(#(String, String)), template: String) -> String {
  workspaces
  |> list.map(fn(pair) {
    let #(name, root) = pair
    case string.contains(template, "++ root ++") {
      True -> name <> "\u{0}qrstuvwx\u{0}" <> root <> "\u{0}"
      False -> name <> "\u{0}qrstuvwx\u{0}"
    }
  })
  |> string.concat
}

pub fn one_listing_reads_every_raw_root_and_an_older_jj_falls_back_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  use #(listed, modern, main) <- albedo_property.run(
    300,
    qcheck.tuple3(workspaces(), qcheck.bool(), qcheck.bounded_int(0, 5)),
  )
  // The main checkout names one listed workspace, or none.
  let main_name = case list.drop(listed, main) {
    [#(name, _, _), ..] -> Some(name)
    [] -> None
  }
  let _ = worktree.delete_tree(worktree.join_path(root, ".jj/working_copy"))
  option.map(main_name, lay_out_checkout(root, _))
  let run = fn(command: local_command.Command) {
    case listing_template(command) {
      Some(template) ->
        case string.contains(template, "++ root ++"), modern {
          True, False ->
            Ok(local_command.Exited(1, "Error: Keyword `root` doesn't exist"))
          _, _ ->
            listed
            |> list.map(fn(item) {
              let #(name, change, has_root) = item
              case string.contains(template, "++ root ++") {
                True ->
                  name
                  <> "\u{0}"
                  <> change
                  <> "\u{0}"
                  <> case has_root {
                    True -> "/trees/" <> name <> " "
                    False -> ""
                  }
                  <> "\u{0}"
                False -> name <> "\u{0}" <> change <> "\u{0}"
              }
            })
            |> string.concat
            |> local_command.Exited(0, _)
            |> Ok
        }
      None -> Error(Nil)
    }
  }
  let expected =
    list.map(listed, fn(item) {
      let #(name, change, has_root) = item
      worktree.VcsEntry(
        name:,
        path: case modern && has_root, main_name == Some(name) {
          True, _ -> Some("/trees/" <> name <> " ")
          False, True -> Some(root)
          False, False -> None
        },
        revision: Some(change),
        branch: None,
      )
    })
  assert extension.provider().list(run, repo) == Ok(expected)
}

type Field {
  Number(field: Int, value: Int)
  Fixed64(field: Int)
  Fixed32(field: Int)
  Bytes(field: Int, value: String)
}

fn varint(value: Int) -> BitArray {
  case value < 128 {
    True -> <<value>>
    False -> {
      let low = value % 128 + 128
      <<low, varint(value / 128):bits>>
    }
  }
}

fn encode(field: Field) -> BitArray {
  case field {
    Number(number, value) -> <<varint(number * 8):bits, varint(value):bits>>
    Fixed64(number) -> <<varint(number * 8 + 1):bits, 0:64>>
    Fixed32(number) -> <<varint(number * 8 + 5):bits, 0:32>>
    Bytes(number, value) -> {
      let bytes = bit_array.from_string(value)
      <<
        varint(number * 8 + 2):bits,
        varint(bit_array.byte_size(bytes)):bits,
        bytes:bits,
      >>
    }
  }
}

fn field() -> Generator(Field) {
  let number = qcheck.bounded_int(1, 20)
  qcheck.from_generators(qcheck.map(number, Fixed64), [
    qcheck.map2(number, qcheck.bounded_int(0, 300_000), Number),
    qcheck.map(number, Fixed32),
    qcheck.map2(number, name(), Bytes),
    qcheck.map(name(), Bytes(3, _)),
  ])
}

/// The checkout message read back names the last field 3 it holds, past
/// fields of every wire type and multi-byte lengths and numbers, and a
/// message cut short names nothing.
pub fn a_checkout_names_its_last_workspace_field_property_test() -> Nil {
  use #(fields, cut) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.generic_list(field(), qcheck.bounded_int(0, 6)),
      qcheck.bounded_int(0, 3),
    ),
  )
  let bytes = list.map(fields, encode) |> bit_array.concat
  let expected =
    list.fold(fields, Error(Nil), fn(found, field) {
      case field {
        Bytes(3, value) -> Ok(value)
        _ -> found
      }
    })
  assert extension.workspace_field(bytes, Error(Nil)) == expected
  let size = bit_array.byte_size(bytes)
  case cut > 0 && size > 0 {
    True -> {
      let assert Ok(short) = bit_array.slice(bytes, 0, size - 1)
      // Dropping the last byte leaves a field incomplete.
      assert extension.workspace_field(short, Error(Nil)) == Error(Nil)
    }
    False -> Nil
  }
}

fn ref_name_gen() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("feat"), [
      qcheck.return("topic-1"),
      qcheck.return("main"),
    ])
  use parts <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 2)))
  string.join(parts, "/")
}

fn create_spec_gen() -> Generator(
  #(String, Option(String), Option(String), String),
) {
  qcheck.tuple4(
    name(),
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(ref_name_gen(), Some),
    ]),
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(ref_name_gen(), Some),
    ]),
    qcheck.map(name(), fn(n) { "/tmp/jjtrees/" <> n }),
  )
}

pub fn create_orders_flags_and_separates_paths_property_test() -> Nil {
  use #(ws_name, revision, branch, path) <- albedo_property.run(
    120,
    create_spec_gen(),
  )
  let root = "/repo"
  let repo = worktree.Repo("jj", root, root, "")
  let spec = worktree.CreateSpec(path:, name: ws_name, revision:, branch:)
  let create_run = fn(command: local_command.Command) {
    let #(flags, rest) = list.split(command.args, list.length(writes))
    assert flags == writes || list.take(command.args, 5) == reads
    case rest, revision {
      ["workspace", "add", name_flag, rev_flag, "--", got_path], Some(rev) -> {
        assert name_flag == "--name=" <> ws_name
        assert rev_flag == "--revision=" <> rev
        assert got_path == path
        Ok(local_command.Exited(0, ""))
      }
      ["workspace", "add", name_flag, "--", got_path], None -> {
        assert name_flag == "--name=" <> ws_name
        assert got_path == path
        Ok(local_command.Exited(0, ""))
      }
      ["bookmark", "set", "-r", "@", "--", got_branch], _ -> {
        assert Some(got_branch) == branch
        Ok(local_command.Exited(0, ""))
      }
      _, _ ->
        case list.drop(command.args, list.length(reads)) {
          ["log", "-r", "@", "--no-graph", "-T", "change_id.shortest(8)"] ->
            Ok(local_command.Exited(0, "qrstuvwx\n"))
          _ -> Error(Nil)
        }
    }
  }
  assert extension.provider().create(create_run, repo, spec)
    == Ok(#(Some("qrstuvwx"), branch))
}

pub fn create_rejects_leading_dash_and_does_not_retry_update_stale_property_test() -> Nil {
  let bad_case =
    qcheck.tuple2(qcheck.map(ref_name_gen(), fn(r) { "-" <> r }), qcheck.bool())
  use #(bad_arg, is_branch) <- albedo_property.run(80, bad_case)
  let provider = extension.provider()
  let repo = worktree.Repo("jj", "/repo", "/repo", "")
  let spec = case is_branch {
    True ->
      worktree.CreateSpec(
        path: "/tmp/wt",
        name: "wt",
        revision: Some("main"),
        branch: Some(bad_arg),
      )
    False ->
      worktree.CreateSpec(
        path: "/tmp/wt",
        name: "wt",
        revision: Some(bad_arg),
        branch: Some("feat"),
      )
  }
  let never_called = fn(_: local_command.Command) {
    panic as "jj should not run for leading-dash revision or bookmark"
  }
  assert result.is_error(provider.create(never_called, repo, spec))

  // Stale working copy errors must NOT trigger `workspace update-stale`.
  let stale_msg =
    "Error: The working copy is stale (run 'jj workspace update-stale' to recover)"
  let no_retry_run = fn(command: local_command.Command) {
    case list.contains(command.args, "update-stale") {
      True -> panic as "must never run jj workspace update-stale"
      False -> Ok(local_command.Exited(1, stale_msg))
    }
  }
  assert result.is_error(provider.list(no_retry_run, repo))
  assert result.is_error(provider.create(
    no_retry_run,
    repo,
    worktree.CreateSpec(
      path: "/tmp/wt",
      name: "wt",
      revision: None,
      branch: None,
    ),
  ))
}

fn scratch() -> String {
  let root =
    "/tmp/albedo_ext_jj_test_" <> int.to_string(int.random(1_000_000_000))
  let assert Ok(Nil) =
    worktree.ensure_dir(worktree.join_path(root, ".jj/repo/store"))
  assert renderer.write_input(
      worktree.join_path(root, ".jj/repo/store/type"),
      "git",
    )
    == Ok(Nil)
  root
}

/// `.jj/working_copy` naming workspace `name`, as jj writes it.
fn lay_out_checkout(checkout: String, name: String) -> Nil {
  let state = worktree.join_path(checkout, ".jj/working_copy")
  let assert Ok(Nil) = worktree.ensure_dir(state)
  assert renderer.write_input(worktree.join_path(state, "type"), "local")
    == Ok(Nil)
  let message =
    bit_array.concat([
      encode(Bytes(2, string.repeat("o", 64))),
      encode(Bytes(3, name)),
    ])
  let assert Ok(Nil) =
    write_bytes(worktree.join_path(state, "checkout"), message)
  Nil
}

@external(erlang, "file", "write_file")
fn erl_write(path: String, bytes: BitArray) -> Dynamic

fn write_bytes(path: String, bytes: BitArray) -> Result(Nil, Nil) {
  let _ = erl_write(path, bytes)
  Ok(Nil)
}

/// A workspace of `root`'s repository at `root/dir`, named `name`.
fn lay_out_workspace(root: String, dir: String, name: String) -> String {
  let path = worktree.join_path(root, dir)
  let assert Ok(Nil) = worktree.ensure_dir(worktree.join_path(path, ".jj"))
  assert renderer.write_input(
      worktree.join_path(path, ".jj/repo"),
      "../../.jj/repo",
    )
    == Ok(Nil)
  lay_out_checkout(path, name)
  path
}

/// A runner that lists `workspaces`, forgets only `wt`, answers jj 0.46,
/// and hands every other command to `rest`.
fn listing(
  workspaces: List(#(String, String)),
  forgets: fn() -> Nil,
  rest: fn(List(String)) -> Result(local_command.Outcome, Nil),
) -> local_command.Runner {
  fn(command: local_command.Command) {
    case
      listing_template(command),
      list.split(command.args, list.length(writes))
    {
      Some(template), _ ->
        Ok(local_command.Exited(0, printed(workspaces, template)))
      None, #(flags, ["workspace", "forget", "--", "wt"]) if flags == writes -> {
        forgets()
        Ok(local_command.Exited(0, ""))
      }
      None, _ ->
        case command.args {
          ["--version"] -> Ok(local_command.Exited(0, "jj 0.46.0\n"))
          args -> rest(args)
        }
    }
  }
}

fn refuse(args: List(String)) -> Result(local_command.Outcome, Nil) {
  panic as { "unexpected jj call: " <> string.join(args, " ") }
}

/// A directory that is not the named workspace of this repository is never
/// removed or forgotten, force or not: renamed, replaced by another
/// repository, a copy of the workspace, or unreadable.
pub fn remove_refuses_what_the_directory_does_not_confirm_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let provider = extension.provider()
  let forget = fn() { panic as "an unconfirmed name must not be forgotten" }
  let owned = [#("default", root), #("wt", root <> "/wt")]
  let wt = lay_out_workspace(root, "wt", "wt")

  let check = fn(run, path) {
    list.each([True, False], fn(force) {
      let assert Error(worktree.Elsewhere(_)) =
        provider.remove(run, repo, "wt", path, force)
      Nil
    })
  }
  // Renamed: the directory says it is `renamed`, whatever jj lists.
  lay_out_checkout(wt, "renamed")
  check(listing(owned, forget, refuse), wt)
  lay_out_checkout(wt, "wt")
  // A copy of `wt`: it names `wt`, but jj records `wt` elsewhere.
  let copy = lay_out_workspace(root, "copy", "wt")
  check(listing(owned, forget, refuse), copy)
  // Another repository's workspace named `wt`.
  let other = scratch()
  let foreign = lay_out_workspace(other, "wt", "wt")
  check(listing([#("wt", foreign)], forget, refuse), foreign)
  // Not a workspace at all, or one whose working copy cannot be read.
  let plain = worktree.join_path(root, "plain")
  let assert Ok(Nil) = worktree.ensure_dir(plain)
  check(listing([#("wt", plain)], forget, refuse), plain)
  let _ = worktree.delete_tree(worktree.join_path(wt, ".jj/working_copy/type"))
  check(listing(owned, forget, refuse), wt)
  lay_out_checkout(wt, "wt")
  // Workspaces jj cannot list.
  check(fn(_) { Ok(local_command.Exited(1, "no repo")) }, wt)
  let _ = worktree.delete_tree(root)
  let _ = worktree.delete_tree(other)
  Nil
}

pub fn remove_forgets_a_confirmed_workspace_and_fails_closed_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let provider = extension.provider()
  let wt = lay_out_workspace(root, "wt", "wt")
  let owned = [#("default", root), #("wt", wt)]

  // Force checks only what the directory is.
  let #(forgot, forgets) = counter()
  let forced =
    listing(owned, forgot, fn(args) {
      panic as {
        "force should only list and forget: " <> string.join(args, " ")
      }
    })
  assert provider.remove(forced, repo, "wt", wt, True) == Ok(Nil)
  assert forgets() == 1
  // Regression: with no recorded root, as a jj before 0.39 lists every
  // workspace, a checkout jj forgot cannot be told from a newer workspace
  // that took its name elsewhere, so nothing is forgotten, force or not.
  list.each([True, False], fn(force) {
    let assert Error(worktree.Elsewhere(_)) =
      provider.remove(
        listing(
          [#("wt", "")],
          fn() { panic as "forgot a name whose root is unknown" },
          refuse,
        ),
        repo,
        "wt",
        wt,
        force,
      )
    Nil
  })
  assert worktree.is_file(wt <> "/.jj/repo")

  // jj forgot it already: force deletes it, but nothing can check it first.
  let forgotten = listing([#("default", root)], fn() { panic as "gone" }, refuse)
  assert provider.remove(forgotten, repo, "wt", wt, True) == Ok(Nil)
  let assert Error(worktree.Unclean(_)) =
    provider.remove(forgotten, repo, "wt", wt, False)

  // Nothing on disk: jj forgets the name only where it is recorded at a
  // directory that is gone, never one whose root is unknown or live.
  let missing = worktree.join_path(root, "missing")
  let never = fn() { panic as "forgot a name that may be another's" }
  let gone_root = listing([#("wt", missing)], forgot, refuse)
  assert provider.remove(gone_root, repo, "wt", missing, True) == Ok(Nil)
  assert forgets() == 2
  assert provider.remove(
      listing([#("wt", "")], never, refuse),
      repo,
      "wt",
      missing,
      False,
    )
    == Ok(Nil)
  assert provider.remove(
      listing([#("wt", root)], never, refuse),
      repo,
      "wt",
      missing,
      False,
    )
    == Ok(Nil)

  // Without force, a check that cannot run refuses, and nothing is forgotten.
  let no_diff =
    listing(owned, fn() { panic as "forgot after a failed check" }, fn(args) {
      case list.drop(args, list.length(reads)) {
        ["diff", "-r", "@", "--name-only"] ->
          Ok(local_command.Exited(1, "stale repo"))
        _ -> Error(Nil)
      }
    })
  let assert Error(worktree.Unclean(_)) =
    provider.remove(no_diff, repo, "wt", wt, False)

  check_old_versions(owned, repo, wt)
  let _ = worktree.delete_tree(root)
  Nil
}

fn check_old_versions(
  owned: List(#(String, String)),
  repo: worktree.Repo,
  wt: String,
) -> Nil {
  let provider = extension.provider()
  // A jj too old to name tracked objects cannot verify a clean checkout.
  let old = fn(version) {
    fn(command: local_command.Command) {
      case command.args {
        ["--version"] -> Ok(local_command.Exited(0, version))
        _ ->
          listing(owned, fn() { panic as "verified by an old jj" }, refuse)(
            command,
          )
      }
    }
  }
  list.each(
    ["jj 0.45.1\n", "jj 0.9.0-dev\n", "jj 0.46.0-rc.1\n", "not jj\n"],
    fn(version) {
      let assert Error(worktree.Unclean(_)) =
        provider.remove(old(version), repo, "wt", wt, False)
      Nil
    },
  )
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

/// A store that is not git names objects by a hash this side cannot
/// compute, so each file's bytes come from `jj file show`, with `--` before
/// the fileset even for a name that starts with `-`.
pub fn remove_checks_a_non_git_store_with_file_show_test() -> Nil {
  let root = scratch()
  assert renderer.write_input(
      worktree.join_path(root, ".jj/repo/store/type"),
      "simple",
    )
    == Ok(Nil)
  let wt = lay_out_workspace(root, "wt", "wt")
  let repo = worktree.Repo("jj", root, root, "")
  let file = worktree.join_path(wt, "-keep.txt")
  assert renderer.write_input(file, "committed\n") == Ok(Nil)
  let _ = change_mode(file, 0o644)
  let #(forgot, forgets) = counter()
  let run = fn(kind: String) {
    listing([#("default", root), #("wt", wt)], forgot, fn(args) {
      case list.drop(args, list.length(reads)) {
        ["diff", "-r", "@", "--name-only"] -> Ok(local_command.Exited(0, ""))
        ["file", "list", "-r", "@", "-T", _, "--"] ->
          Ok(local_command.Exited(0, kind <> "\tfalse\tabc123\t-keep.txt\u{0}"))
        ["file", "show", "-r", "@", "--", "root-file:\"-keep.txt\""] ->
          Ok(local_command.Exited(0, "committed\n"))
        _ -> Error(Nil)
      }
    })
  }
  let provider = extension.provider()
  assert provider.remove(run("file"), repo, "wt", wt, False) == Ok(Nil)
  assert forgets() == 1

  // A changed file, an untracked one, a new execute bit, or an entry that
  // is not a plain file each refuses.
  assert renderer.write_input(file, "dirty\n") == Ok(Nil)
  let assert Error(worktree.Unclean(_)) =
    provider.remove(run("file"), repo, "wt", wt, False)
  assert renderer.write_input(file, "committed\n") == Ok(Nil)
  let _ = change_mode(file, 0o755)
  let assert Error(worktree.Unclean(_)) =
    provider.remove(run("file"), repo, "wt", wt, False)
  let _ = change_mode(file, 0o644)
  let assert Error(worktree.Unclean(_)) =
    provider.remove(run("conflict"), repo, "wt", wt, False)
  assert renderer.write_input(
      worktree.join_path(wt, "untracked.txt"),
      "extra\n",
    )
    == Ok(Nil)
  let assert Error(worktree.Unclean(_)) =
    provider.remove(run("file"), repo, "wt", wt, False)
  assert forgets() == 1
  let _ = worktree.delete_tree(root)
  Nil
}

// Counting.

@external(erlang, "erlang", "put")
fn dictionary_put(key: String, value: Int) -> Dynamic

@external(erlang, "erlang", "get")
fn dictionary_get(key: String) -> Dynamic

/// A callback that counts its calls, and how many there have been.
fn counter() -> #(fn() -> Nil, fn() -> Int) {
  let key = "count-" <> int.to_string(int.random(1_000_000_000))
  let read = fn() {
    decode.run(dictionary_get(key), decode.int) |> result.unwrap(0)
  }
  let bump = fn() {
    let _ = dictionary_put(key, read() + 1)
    Nil
  }
  #(bump, read)
}

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_raw_name(path: BitArray, bytes: BitArray) -> Dynamic

/// The atoms `os:type/0` answers with on macOS.
type OsName {
  Unix
  Darwin
}

@external(erlang, "os", "type")
fn os_type() -> #(OsName, OsName)

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

/// `.jj/repo` is a pointer the file system resolves, a link before a `..`
/// followed first, as jj resolves it: a pointer that only reads as this
/// repository's store is another's, and one that reaches it through a
/// linked parent is this repository's.
pub fn remove_resolves_the_store_pointer_as_jj_does_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let provider = extension.provider()
  let wt = lay_out_workspace(root, "wt", "wt")
  let owned = [#("default", root), #("wt", wt)]
  let pointer = worktree.join_path(wt, ".jj/repo")
  let jump = worktree.join_path(wt, ".jj/jump")

  // `wt/.jj/jump/../../../.jj/repo` reads as `root/.jj/repo`, but `jump`
  // leads three levels into another repository, whose store it reaches.
  let other = scratch()
  let deep = worktree.join_path(other, "x/y/z")
  let assert Ok(Nil) = worktree.ensure_dir(deep)
  let _ = make_symlink(deep, jump)
  assert renderer.write_input(pointer, "jump/../../../.jj/repo") == Ok(Nil)
  let refuse_forget = fn() { panic as "forgot another repository's workspace" }
  list.each([True, False], fn(force) {
    let assert Error(worktree.Elsewhere(_)) =
      provider.remove(
        listing(owned, refuse_forget, refuse),
        repo,
        "wt",
        wt,
        force,
      )
    Nil
  })

  // `wt/.jj/jump/../../.jj/repo` reads as `wt/.jj/repo`, but `jump` leads
  // two levels into this repository, so it is this repository's store.
  let _ = worktree.delete_tree(jump)
  let inner = worktree.join_path(root, "a/b")
  let assert Ok(Nil) = worktree.ensure_dir(inner)
  let _ = make_symlink(inner, jump)
  assert renderer.write_input(pointer, "jump/../../.jj/repo") == Ok(Nil)
  let #(forgot, forgets) = counter()
  assert provider.remove(listing(owned, forgot, refuse), repo, "wt", wt, True)
    == Ok(Nil)
  assert forgets() == 1
  let _ = worktree.delete_tree(root)
  let _ = worktree.delete_tree(other)
  Nil
}

/// A runner whose `workspace list` answers `first` once and `then` after,
/// as when a workspace is renamed and its name reused during a removal.
fn relisting(
  first: List(#(String, String)),
  then: List(#(String, String)),
) -> local_command.Runner {
  let #(listed, listings) = counter()
  fn(command: local_command.Command) {
    case listing_template(command) {
      Some(template) -> {
        let shown = case listings() {
          0 -> first
          _ -> then
        }
        listed()
        Ok(local_command.Exited(0, printed(shown, template)))
      }
      None ->
        listing(first, fn() { panic as "forgot a reused name" }, refuse)(command)
    }
  }
}

/// The forget is bound to the root the removal checked: a name that jj
/// lists elsewhere by the time of the forget is not forgotten.
pub fn remove_forgets_only_the_root_it_checked_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let provider = extension.provider()
  let wt = lay_out_workspace(root, "wt", "wt")
  let moved = [#("default", root), #("wt", root <> "/reused")]
  let assert Error(worktree.Elsewhere(_)) =
    provider.remove(
      relisting([#("default", root), #("wt", wt)], moved),
      repo,
      "wt",
      wt,
      True,
    )
  let missing = worktree.join_path(root, "missing")
  let assert Error(worktree.Elsewhere(_)) =
    provider.remove(
      relisting([#("wt", missing)], moved),
      repo,
      "wt",
      missing,
      True,
    )
  let _ = worktree.delete_tree(root)
  Nil
}

/// What this side cannot read refuses rather than reads as clean or gone:
/// a root or a path whose directory cannot be inspected, a diff that prints
/// anything, output cut at the cap, and a file name that is not UTF-8.
pub fn remove_refuses_what_it_cannot_read_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let provider = extension.provider()
  let refuse_forget = fn() { panic as "forgot what could not be read" }

  // A recorded root, or the path itself, behind a directory this user
  // cannot search.
  let locked = worktree.join_path(root, "locked")
  let assert Ok(Nil) = worktree.ensure_dir(worktree.join_path(locked, "wt"))
  let _ = change_mode(locked, 0o000)
  let missing = worktree.join_path(root, "missing")
  let behind = worktree.join_path(locked, "wt")
  let assert Error(worktree.Elsewhere(_)) =
    provider.remove(
      listing([#("wt", behind)], refuse_forget, refuse),
      repo,
      "wt",
      missing,
      True,
    )
  let assert Error(worktree.Elsewhere(_)) =
    provider.remove(
      listing([#("wt", behind)], refuse_forget, refuse),
      repo,
      "wt",
      behind,
      True,
    )
  let _ = change_mode(locked, 0o755)

  // A clean git-store workspace with no files, whose commands each answer
  // as `answer` says.
  let wt = lay_out_workspace(root, "wt", "wt")
  let owned = [#("default", root), #("wt", wt)]
  let run = fn(answer: fn(List(String)) -> local_command.Outcome) {
    listing(owned, refuse_forget, fn(args) {
      Ok(answer(list.drop(args, list.length(reads))))
    })
  }

  let #(forgot, forgets) = counter()
  assert provider.remove(
      listing(owned, forgot, fn(args) {
        Ok(clean(list.drop(args, list.length(reads))))
      }),
      repo,
      "wt",
      wt,
      False,
    )
    == Ok(Nil)
  assert forgets() == 1
  // A name that is only whitespace is still a changed file.
  let assert Error(worktree.Unclean(_)) =
    provider.remove(
      run(fn(args) {
        case args {
          ["diff", ..] -> local_command.Exited(0, " \n")
          _ -> clean(args)
        }
      }),
      repo,
      "wt",
      wt,
      False,
    )
  // A file list past the cap may have left out a tracked file.
  let assert Error(worktree.Unclean(_)) =
    provider.remove(
      run(fn(args) {
        case args {
          ["file", ..] -> local_command.Truncated(0, "")
          _ -> clean(args)
        }
      }),
      repo,
      "wt",
      wt,
      False,
    )
  // A file whose name is not UTF-8. APFS refuses to create one, so macOS has
  // none to find.
  case os_type() == #(Unix, Darwin) {
    True -> Nil
    False -> {
      let _ = write_raw_name(<<wt:utf8, "/x":utf8, 255>>, <<"draft":utf8>>)
      let assert Error(worktree.Unclean(_)) =
        provider.remove(run(clean), repo, "wt", wt, False)
      Nil
    }
  }
  let assert True = worktree.is_file(wt <> "/.jj/repo")
  let _ = worktree.delete_tree(root)
  Nil
}

fn clean(args: List(String)) -> local_command.Outcome {
  case args {
    ["diff", "-r", "@", "--name-only"] -> local_command.Exited(0, "")
    ["file", "list", "-r", "@", "-T", _, "--"] -> local_command.Exited(0, "")
    _ -> panic as { "unexpected jj call: " <> string.join(args, " ") }
  }
}

/// A workspace listing cut at the cap, or one that fails for any reason
/// but a jj without the `root` keyword, is a failure, not the older
/// listing.
pub fn only_a_missing_root_keyword_falls_back_test() -> Nil {
  let root = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  list.each(
    [
      local_command.TimedOut,
      local_command.Exited(1, "Error: The working copy is stale"),
      local_command.Truncated(0, "wt\u{0}qrstuvwx\u{0}/trees/wt\u{0}"),
    ],
    fn(answer) {
      let run = fn(command) {
        case listing_template(command) {
          Some(template) ->
            case string.contains(template, "++ root ++") {
              True -> Ok(answer)
              False -> panic as "fell back on a failure"
            }
          None -> Error(Nil)
        }
      }
      let assert Error(_) = extension.provider().list(run, repo)
      Nil
    },
  )
  let _ = worktree.delete_tree(root)
  Nil
}

/// A failed bookmark undoes the creation only for the checkout this
/// creation made: a directory put in its place stays, and its name is not
/// forgotten.
pub fn a_failed_bookmark_undoes_only_the_checkout_it_made_test() -> Nil {
  let root = scratch()
  let other = scratch()
  let repo = worktree.Repo("jj", root, root, "")
  let path = worktree.join_path(root, "made")
  let run = fn(command: local_command.Command) {
    case list.split(command.args, list.length(writes)) {
      #(_, ["workspace", "add", "--name=made", "--", _]) -> {
        let _ = lay_out_workspace(root, "made", "made")
        Ok(local_command.Exited(0, ""))
      }
      #(_, ["bookmark", "set", "-r", "@", "--", "feat"]) -> {
        // Replaced before the cleanup: another repository's workspace.
        let _ = rename(path, path <> "-moved")
        let assert Ok(Nil) =
          worktree.ensure_dir(worktree.join_path(path, ".jj"))
        assert renderer.write_input(
            worktree.join_path(path, ".jj/repo"),
            worktree.join_path(other, ".jj/repo"),
          )
          == Ok(Nil)
        lay_out_checkout(path, "made")
        Ok(local_command.Exited(1, "Error: bookmark refused"))
      }
      _ ->
        listing(
          [#("default", root), #("made", path)],
          fn() { panic as "forgot a replaced checkout" },
          refuse,
        )(command)
    }
  }
  let assert Error(_) =
    extension.provider().create(
      run,
      repo,
      worktree.CreateSpec(
        path:,
        name: "made",
        revision: None,
        branch: Some("feat"),
      ),
    )
  assert worktree.is_file(worktree.join_path(path, ".jj/repo"))
  assert worktree.is_dir(path <> "-moved")
  let _ = worktree.delete_tree(root)
  let _ = worktree.delete_tree(other)
  Nil
}

/// Versions order as semantic versions: a prerelease or development build
/// of 0.46.0 is older than 0.46.0, build metadata is ignored, and anything
/// else is unreadable.
pub fn a_jj_version_orders_as_a_semantic_version_property_test() -> Nil {
  let pre =
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("rc.1"),
      qcheck.return("0123abcd"),
    ])
  use #(#(major, minor, patch), #(pre, build, two)) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.tuple3(
        qcheck.bounded_int(0, 1),
        qcheck.bounded_int(44, 48),
        qcheck.bounded_int(0, 2),
      ),
      qcheck.tuple3(pre, qcheck.bool(), qcheck.bool()),
    ),
  )
  // `0.46` with no patch is `0.46.0`.
  let patch = case two {
    True -> 0
    False -> patch
  }
  let printed =
    "jj "
    <> int.to_string(major)
    <> "."
    <> int.to_string(minor)
    <> case two {
      True -> ""
      False -> "." <> int.to_string(patch)
    }
    <> case pre {
      "" -> ""
      _ -> "-" <> pre
    }
    <> case build {
      True -> "+nix"
      False -> ""
    }
    <> "\n"
  let found = extension.Version(major, minor, patch, pre)
  let newer =
    major > 0 || minor > 46 || minor == 46 && { patch > 0 || pre == "" }
  assert extension.check_version(printed)
    == case newer {
      True -> extension.Supported(found)
      False -> extension.TooOld(found)
    }
}

pub fn an_unreadable_jj_version_is_named_test() -> Nil {
  list.each(["", "not jj", "jj 0.46.x", "jj 0.46.0-", "jj -1.46.0"], fn(text) {
    assert extension.check_version(text) == extension.Unreadable(text)
  })
}

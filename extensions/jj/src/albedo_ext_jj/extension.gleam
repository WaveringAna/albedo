import albedo_ext_jj/stderr
import albedo_sdk/extension
import albedo_sdk/local_command.{type Runner}
import albedo_sdk/location
import albedo_sdk/worktree
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

const quiet = [
  "--no-pager",
  "--color=never",
  "--config",
  "signing.behavior=drop",
]

const repo_suffix = "/.jj/repo"

/// A file `@` records: its type, whether it is executable, and its object
/// id. `kind` is jj's `file_type`: `file`, `symlink`, `tree`,
/// `git-submodule`, or `conflict`.
type Tracked {
  Tracked(path: String, kind: String, executable: Bool, id: String)
}

/// Each workspace's raw name, change, and recorded root, each ended by NUL,
/// which neither a name nor a path can hold: a name jj would quote, or a root
/// with a tab or trailing space, reads back exactly. `root` is a keyword in jj
/// newer than 0.38 and is empty for a workspace created before jj recorded roots.
const listing =
  "stringify(name) ++ \"\\0\" ++ target.change_id().shortest(8) ++ \"\\0\" ++ root ++ \"\\0\""

/// The listing an older jj answers, without roots.
const legacy_listing =
  "stringify(name) ++ \"\\0\" ++ target.change_id().shortest(8) ++ \"\\0\""

/// The oldest jj whose `file list` template names each file's object id
/// (`normal_value`), which a removal without force needs to tell a clean
/// checkout from a changed one.
const verifying_jj = #(0, 46)

/// What `@` records for each file, NUL-separated so any path survives.
const tracked_listing =
  "file_type ++ \"\\t\" ++ executable ++ \"\\t\" ++ normal_value ++ \"\\t\" ++ path ++ \"\\0\""

pub fn extension() -> extension.Extension {
  extension.Extension(
    "jj",
    "Jujutsu workspaces as isolated worktrees.",
    [],
    [extension.WorktreePlugin(provider())],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// No state: every listing asks jj, so a renamed, forgotten, or recreated
/// workspace never answers with an old root.
pub fn provider() -> worktree.Provider {
  worktree.Provider(
    kind: "jj",
    detect: detect,
    create: create,
    list: list_workspaces,
    remove: remove,
    adopt: None,
  )
}

fn detect(run: Runner, dir: String) -> Option(worktree.Repo) {
  let start = location.normalise_absolute_path(dir)
  use checkout <- option.map(
    worktree.find_checkout(start, fn(dir) {
      worktree.is_dir(worktree.join_path(dir, ".jj"))
    }),
  )
  worktree.Repo(
    kind: "jj",
    root: main_root(run, checkout),
    checkout: checkout,
    subdir: worktree.relative_subdir(checkout, start),
  )
}

/// The path of the store `.jj/repo` names for the workspace at `checkout`,
/// as jj's `Workspace::load` finds it: the directory itself in the main
/// workspace, or else the pointer file's bytes, unchanged, joined to the
/// `.jj` directory. The path is left for the file system to resolve, so a
/// symbolic link before a `..` is followed before the `..` applies, as jj
/// sees it.
fn store_path(checkout: String) -> Result(String, String) {
  let jj_dir = worktree.join_path(checkout, ".jj")
  let entry = worktree.join_path(jj_dir, "repo")
  case worktree.is_dir(entry) {
    True -> Ok(entry)
    False -> {
      use bytes <- result.try(
        worktree.read_regular(entry, 65_536)
        |> result.replace_error("cannot read " <> entry),
      )
      use pointer <- result.try(
        bit_array.to_string(bytes)
        |> result.replace_error(entry <> " is not a UTF-8 path"),
      )
      case pointer {
        "/" <> _ -> Ok(pointer)
        _ -> Ok(jj_dir <> "/" <> pointer)
      }
    }
  }
}

/// Which directory the store of the workspace at `checkout` is.
fn store_identity(checkout: String) -> Result(worktree.Identity, String) {
  use store <- result.try(store_path(checkout))
  worktree.resolved_identity(store)
  |> result.replace_error("cannot resolve jj store " <> store)
}

/// The store path, normalized for naming the repository's root. Identity
/// checks never compare these strings; `store_identity` compares the
/// directories.
fn jj_repo_dir(checkout: String) -> String {
  case store_path(checkout) {
    Ok("/" <> _ as path) -> location.normalise_absolute_path(path)
    _ -> worktree.join_path(checkout, ".jj/repo")
  }
}

fn main_root(run: Runner, checkout: String) -> String {
  let real =
    jj_read(run, ["root"], [], checkout, 5000)
    |> result.map(string.trim)
    |> result.unwrap(checkout)
  let target = jj_repo_dir(real)
  worktree.strip_suffix(target, repo_suffix) |> option.unwrap(real)
}

fn jj_read(
  run: Runner,
  args: List(String),
  tail: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  run_jj(run, ["--ignore-working-copy", ..quiet], args, tail, cwd, timeout_ms)
}

fn jj_write(
  run: Runner,
  args: List(String),
  tail: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  run_jj(run, quiet, args, tail, cwd, timeout_ms)
}

fn run_jj(
  run: Runner,
  global_flags: List(String),
  args: List(String),
  tail: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  let full = list.flatten([global_flags, args, tail])
  worktree.exec(run, "jj", full, cwd, timeout_ms)
}

fn safe_arg(value: String, label: String) -> Result(String, String) {
  case value {
    "-" <> _ -> Error("jj " <> label <> " cannot start with '-': " <> value)
    _ -> Ok(value)
  }
}

fn optional_safe(
  value: Option(String),
  label: String,
) -> Result(Option(String), String) {
  case worktree.present(value) {
    Some(present) -> safe_arg(present, label) |> result.map(Some)
    None -> Ok(None)
  }
}

fn create(
  run: Runner,
  repo: worktree.Repo,
  spec: worktree.CreateSpec,
) -> Result(#(Option(String), Option(String)), String) {
  use revision <- result.try(optional_safe(spec.revision, "revision"))
  use branch <- result.try(optional_safe(spec.branch, "bookmark"))
  let base = ["workspace", "add", "--name=" <> spec.name]
  let args = case revision {
    Some(rev) -> list.append(base, ["--revision=" <> rev])
    None -> base
  }
  use _ <- result.try(jj_write(
    run,
    args,
    ["--", spec.path],
    repo.checkout,
    30_000,
  ))
  let made = worktree.dir_identity(spec.path)
  use _ <- result.try(case branch {
    Some(name) ->
      jj_write(
        run,
        ["bookmark", "set", "-r", "@"],
        ["--", name],
        spec.path,
        10_000,
      )
      |> result.map_error(fn(err_msg) {
        // Undone as a forced removal would undo it, bound to the checkout
        // this call made: a workspace renamed or replaced since stays.
        worktree.discard_created(
          remove(run, repo, spec.name, spec.path, True),
          spec.path,
          made,
        )
        err_msg
      })
      |> result.replace(Nil)
    None -> Ok(Nil)
  })
  let change =
    jj_read(
      run,
      ["log", "-r", "@", "--no-graph", "-T", "change_id.shortest(8)"],
      [],
      spec.path,
      10_000,
    )
    |> option.from_result
  Ok(#(worktree.present(change), branch))
}

/// Every workspace and its root, in one `jj workspace list`. A workspace
/// with no recorded root is the main checkout when that directory says it
/// is; any other has no known root.
fn list_workspaces(
  run: Runner,
  repo: worktree.Repo,
) -> Result(List(worktree.VcsEntry), String) {
  let read = fn(template) {
    jj_read(run, ["workspace", "list", "-T", template], [], repo.root, 10_000)
  }
  use #(output, width) <- result.map(case read(listing) {
    Ok(output) -> Ok(#(output, 3))
    // Only a jj without the `root` keyword gets the listing without roots;
    // any other failure, a timeout included, is a failure.
    Error(err_msg) ->
      case stderr.lacks_root_keyword(err_msg) {
        True -> read(legacy_listing) |> result.map(fn(output) { #(output, 2) })
        False -> Error(err_msg)
      }
  })
  let main = checkout_name(repo.root) |> option.from_result
  string.split(output, "\u{0000}")
  |> list.sized_chunk(width)
  |> list.filter_map(parse_workspace(repo, main, _))
}

fn parse_workspace(
  repo: worktree.Repo,
  main: Option(String),
  fields: List(String),
) -> Result(worktree.VcsEntry, Nil) {
  let #(name, change, root) = case fields {
    [name, change, root] -> #(name, change, root)
    [name, change] -> #(name, change, "")
    _ -> #("", "", "")
  }
  case name, change {
    "", _ | _, "" -> Error(Nil)
    _, _ ->
      Ok(worktree.VcsEntry(
        name: name,
        path: case root {
          "" if main == Some(name) -> Some(repo.root)
          "" -> None
          recorded -> Some(recorded)
        },
        revision: worktree.present(Some(change)),
        branch: None,
      ))
  }
}

/// Removes workspace `name` at `path` once the directory itself says it is
/// that workspace of this repository: its `.jj/repo` is this repository's
/// store and its working copy names `name`. Names alone cannot say this: a
/// rename, or a forget and a new workspace under the old name, moves a name
/// off its directory, and a directory can be replaced by another repository.
/// What cannot be confirmed is `Elsewhere`, which force never overrides.
fn remove(
  run: Runner,
  repo: worktree.Repo,
  name: String,
  path: String,
  force: Bool,
) -> Result(Nil, worktree.RemoveError) {
  use entries <- result.try(
    list_workspaces(run, repo)
    |> result.map_error(fn(err_msg) {
      worktree.Elsewhere(
        "could not read jj workspaces to remove '" <> name <> "': " <> err_msg,
      )
    }),
  )
  let recorded =
    list.find(entries, fn(entry) { entry.name == name }) |> option.from_result
  use here <- result.try(
    worktree.dir_identity(path) |> result.map_error(worktree.Elsewhere),
  )
  case here {
    // Nothing on disk to lose. jj forgets the name only where it is recorded
    // at a directory confirmed gone: a name whose root is unknown, lives on,
    // or cannot be inspected belongs to another workspace, or may.
    None ->
      case recorded {
        Some(worktree.VcsEntry(path: Some(root), ..)) -> {
          use gone <- result.try(case root == path {
            True -> Ok(True)
            False ->
              worktree.dir_identity(root)
              |> result.map(option.is_none)
              |> result.map_error(worktree.Elsewhere)
          })
          case gone {
            True -> forget(run, repo, name, Some(root), force)
            False -> Ok(Nil)
          }
        }
        _ -> Ok(Nil)
      }
    Some(checked) -> {
      use _ <- result.try(
        confirm_identity(repo, name, path)
        |> result.map_error(worktree.Elsewhere),
      )
      case recorded {
        // Forgotten already, as by a removal that could not delete the
        // directory: jj can no longer say whether it is clean.
        None if force -> Ok(Nil)
        None ->
          Error(worktree.Unclean(
            "jj no longer records workspace '"
            <> name
            <> "', so its changes at "
            <> path
            <> " cannot be checked; pass force=True to delete it",
          ))
        Some(entry) -> {
          // A copy of the workspace's directory is not its checkout. Without
          // a recorded root (jj 0.38 and older list none, and newer ones
          // none for a workspace made before them), this directory cannot be
          // told from a newer workspace that took the name after jj forgot
          // this one, and forgetting the name would forget that one.
          use root <- result.try(recorded_root(name, path, entry.path))
          use _ <- result.try(guard_unforced(run, repo, name, path, force))
          // The checks above read the directory over time; it must still be
          // the one they started on, and still this workspace.
          use _ <- result.try(confirm_unchanged(
            repo,
            name,
            path,
            worktree.dir_identity(path) == Ok(Some(checked)),
          ))
          forget(run, repo, name, Some(root), force)
        }
      }
    }
  }
}

fn recorded_root(
  name: String,
  path: String,
  recorded_path: Option(String),
) -> Result(String, worktree.RemoveError) {
  case recorded_path {
    Some(root) ->
      case worktree.same_dir(root, path) {
        True -> Ok(root)
        False ->
          Error(worktree.Elsewhere(
            "jj workspace '" <> name <> "' is at " <> root <> ", not " <> path,
          ))
      }
    None ->
      Error(worktree.Elsewhere(
        "jj does not record where workspace '"
        <> name
        <> "' is, so "
        <> path
        <> " cannot be confirmed as it; run `jj workspace forget "
        <> name
        <> "` first if it is",
      ))
  }
}

fn guard_unforced(
  run: Runner,
  repo: worktree.Repo,
  name: String,
  path: String,
  force: Bool,
) -> Result(Nil, worktree.RemoveError) {
  use <- bool.guard(when: force, return: Ok(Nil))
  guard_changes(run, repo, name, path)
  |> result.map_error(worktree.Unclean)
}

fn confirm_unchanged(
  repo: worktree.Repo,
  name: String,
  path: String,
  unchanged: Bool,
) -> Result(Nil, worktree.RemoveError) {
  use <- bool.guard(
    when: !unchanged,
    return: Error(worktree.Elsewhere(
      path <> " changed while jj workspace '" <> name <> "' was checked",
    )),
  )
  confirm_identity(repo, name, path)
  |> result.map_error(worktree.Elsewhere)
}

/// Forget `name` only while jj still lists it at `root`, the root the
/// removal checked: a rename and a new workspace under the name since the
/// check is another workspace's. jj has no forget conditional on a root, so
/// a change between this listing and the forget itself goes unseen.
fn forget(
  run: Runner,
  repo: worktree.Repo,
  name: String,
  root: Option(String),
  force: Bool,
) -> Result(Nil, worktree.RemoveError) {
  use entries <- result.try(
    list_workspaces(run, repo)
    |> result.map_error(fn(err_msg) {
      worktree.Elsewhere(
        "could not read jj workspaces before forgetting '"
        <> name
        <> "': "
        <> err_msg,
      )
    }),
  )
  case list.find(entries, fn(entry) { entry.name == name }) {
    Ok(entry) if entry.path == root ->
      case
        jj_write(run, ["workspace", "forget"], ["--", name], repo.root, 15_000)
      {
        Error(err_msg) if !force -> Error(worktree.Unclean(err_msg))
        _ -> Ok(Nil)
      }
    _ ->
      Error(worktree.Elsewhere(
        "jj workspace '" <> name <> "' changed while it was being removed",
      ))
  }
}

/// That `path` is jj workspace `name` of `repo`, as the directory records
/// it: its store is the repository's, the same directory as jj resolves
/// each, and its working copy names `name`.
fn confirm_identity(
  repo: worktree.Repo,
  name: String,
  path: String,
) -> Result(Nil, String) {
  use store <- result.try(
    store_identity(path)
    |> result.map_error(fn(err) { path <> " is not a jj workspace: " <> err }),
  )
  use own <- result.try(
    store_identity(repo.root)
    |> result.map_error(fn(err) {
      repo.root <> " is not a jj repository: " <> err
    }),
  )
  use <- bool.guard(
    store != own,
    Error(path <> " is a workspace of another jj repository, not " <> repo.root),
  )
  use found <- result.try(
    checkout_name(path)
    |> result.replace_error("cannot read which jj workspace " <> path <> " is"),
  )
  case found == name {
    True -> Ok(Nil)
    False ->
      Error(path <> " is jj workspace '" <> found <> "', not '" <> name <> "'")
  }
}

/// The workspace name a local working copy records: field 3 of jj's
/// `.jj/working_copy/checkout` message.
fn checkout_name(checkout: String) -> Result(String, Nil) {
  let state = worktree.join_path(checkout, ".jj/working_copy")
  use kind <- result.try(worktree.read_regular(
    worktree.join_path(state, "type"),
    4096,
  ))
  use <- bool.guard(
    bit_array.to_string(kind) |> result.map(string.trim) != Ok("local"),
    Error(Nil),
  )
  use bytes <- result.try(worktree.read_regular(
    worktree.join_path(state, "checkout"),
    1_048_576,
  ))
  workspace_field(bytes, Error(Nil))
}

/// The last field 3 of a protobuf message, as protobuf reads a repeated
/// singular field; a malformed message has none.
@internal
pub fn workspace_field(
  bytes: BitArray,
  found: Result(String, Nil),
) -> Result(String, Nil) {
  case bytes {
    <<>> -> found
    _ -> {
      use #(key, rest) <- result.try(varint(bytes, 0, 1))
      case key % 8 {
        0 -> {
          use #(_, rest) <- result.try(varint(rest, 0, 1))
          workspace_field(rest, found)
        }
        1 ->
          case rest {
            <<_:bytes-size(8), rest:bytes>> -> workspace_field(rest, found)
            _ -> Error(Nil)
          }
        2 -> workspace_bytes_field(key, rest, found)
        5 ->
          case rest {
            <<_:bytes-size(4), rest:bytes>> -> workspace_field(rest, found)
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }
  }
}

fn workspace_bytes_field(
  key: Int,
  rest: BitArray,
  found: Result(String, Nil),
) -> Result(String, Nil) {
  use #(size, rest) <- result.try(varint(rest, 0, 1))
  case rest {
    <<value:bytes-size(size), rest:bytes>> ->
      workspace_field(rest, case key / 8 {
        3 -> bit_array.to_string(value)
        _ -> found
      })
    _ -> Error(Nil)
  }
}

fn varint(
  bytes: BitArray,
  value: Int,
  scale: Int,
) -> Result(#(Int, BitArray), Nil) {
  case bytes {
    <<1:1, low:7, rest:bytes>> -> varint(rest, value + low * scale, scale * 128)
    <<0:1, low:7, rest:bytes>> -> Ok(#(value + low * scale, rest))
    _ -> Error(Nil)
  }
}

fn dirty_message(name: String) -> String {
  "worktree '"
  <> name
  <> "' has uncommitted changes in @; commit or abandon them, or pass force=True"
}

/// Inspect uncommitted changes without mutating jj's working-copy snapshot:
/// `jj diff` checks the recorded snapshot (failing closed on errors), then a
/// disk walk compares each working-tree entry with what `@` records: its
/// type, execute bit, and contents or link target. Anything else on disk,
/// an ignored file, a special file, a file name that is not UTF-8, or a
/// `.git` entry, is a change; only the `.git` file a colocated repository's
/// workspace links its git worktree with is not, and then that worktree's
/// git index must hold nothing staged, which `workspace forget` deletes.
fn guard_changes(
  run: Runner,
  repo: worktree.Repo,
  name: String,
  path: String,
) -> Result(Nil, String) {
  use _ <- result.try(verifying_version(run, name, path))
  use diff_out <- result.try(
    jj_read(run, ["diff", "-r", "@", "--name-only"], [], path, 10_000)
    |> result.map_error(fn(err_msg) {
      "could not inspect uncommitted changes in jj workspace '"
      <> name
      <> "': "
      <> err_msg
    }),
  )
  // Any byte is a name or a warning, and neither says the snapshot is clean.
  use <- bool.guard(diff_out != "", Error(dirty_message(name)))
  use linked <- result.try(
    git_link(repo, path) |> result.replace_error(dirty_message(name)),
  )
  use _ <- result.try(case linked {
    True -> nothing_staged(run, name, path)
    False -> Ok(Nil)
  })
  use disk_files <- result.try(worktree.walk_files(path, [".jj"]))
  let disk_files = case linked {
    True -> list.filter(disk_files, fn(rel) { rel != ".git" })
    False -> disk_files
  }
  use tracked <- result.try(tracked_files(run, name, path))
  use _ <- result.try(
    case list.map(tracked, fn(entry) { entry.path }) == disk_files {
      True -> Ok(Nil)
      False -> Error(dirty_message(name))
    },
  )
  let git = git_store(path)
  list.try_each(tracked, matches_disk(run, name, path, git, _))
}

/// Whether `path` holds the `.git` file jj writes into a workspace of a
/// colocated repository: `Ok(False)` when there is no `.git` entry, and an
/// error for any `.git` that is not that file. The file must be regular and
/// hold only `gitdir: <dir>`, and `<dir>` must be this workspace's git
/// worktree of this repository: a directory whose `commondir` is the git
/// directory jj's store exports to and whose `gitdir` names this very file.
fn git_link(repo: worktree.Repo, path: String) -> Result(Bool, Nil) {
  let dot_git = worktree.join_path(path, ".git")
  case worktree.lookup(dot_git) {
    Ok(None) -> Ok(False)
    Ok(Some(worktree.DiskFile(_))) -> {
      use text <- result.try(read_text(dot_git))
      use admin <- result.try(case one_line(text) {
        "gitdir: " <> dir if dir != "" -> Ok(relative_to(path, dir))
        _ -> Error(Nil)
      })
      use common <- result.try(
        read_text(worktree.join_path(admin, "commondir")),
      )
      use back <- result.try(read_text(worktree.join_path(admin, "gitdir")))
      use exported <- result.try(git_dir(repo))
      use common <- result.try(
        worktree.resolved_identity(relative_to(admin, one_line(common))),
      )
      use back <- result.try(
        worktree.resolved_identity(relative_to(admin, one_line(back))),
      )
      use this <- result.try(worktree.resolved_identity(dot_git))
      case common == exported && back == this {
        True -> Ok(True)
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// The git directory the repository's store is backed by, from the store's
/// `git_target`, which names it relative to the store.
fn git_dir(repo: worktree.Repo) -> Result(worktree.Identity, Nil) {
  use store <- result.try(store_path(repo.root) |> result.replace_error(Nil))
  let backend = worktree.join_path(store, "store")
  use target <- result.try(read_text(worktree.join_path(backend, "git_target")))
  worktree.resolved_identity(relative_to(backend, one_line(target)))
}

fn read_text(path: String) -> Result(String, Nil) {
  worktree.read_regular(path, 4096) |> result.try(bit_array.to_string)
}

/// `text` without the one newline that ends it, if any. More than one line
/// is not a pointer.
fn one_line(text: String) -> String {
  case string.split(text, "\n") {
    [line] | [line, ""] -> without_return(line)
    _ -> ""
  }
}

/// `line` without a carriage return that ends it, which git also drops.
fn without_return(line: String) -> String {
  case string.split(line, "\r") {
    [kept, ""] -> kept
    _ -> line
  }
}

/// `target` as a path from `base`, as git and jj join a relative pointer.
fn relative_to(base: String, target: String) -> String {
  case target {
    "/" <> _ -> target
    _ -> base <> "/" <> target
  }
}

/// The colocated workspace's git index holds nothing staged: `jj workspace
/// forget` deletes that git worktree, index included, and staged bytes the
/// checkout no longer shows would go with it.
fn nothing_staged(
  run: Runner,
  name: String,
  path: String,
) -> Result(Nil, String) {
  case
    run(local_command.Command(
      program: "git",
      // A staged gitlink is a change whatever `diff.ignoreSubmodules` says.
      args: [
        "--no-optional-locks", "diff", "--cached", "--quiet",
        "--ignore-submodules=none",
      ],
      cwd: path,
      timeout_ms: 10_000,
      merge_stderr: True,
      cap: 65_536,
    ))
  {
    Ok(local_command.Exited(0, _)) -> Ok(Nil)
    Ok(local_command.Exited(1, _)) -> Error(dirty_message(name))
    _ ->
      Error(
        "could not inspect the git index of jj workspace '"
        <> name
        <> "'; pass force=True to discard it",
      )
  }
}

/// What a `jj --version` says about removing without force, which needs a
/// jj whose `file list` template names each file's object id.
pub type VersionCheck {
  /// At least `verifying_jj`.
  Supported(found: Version)
  /// Older, or a prerelease or development build of `verifying_jj` itself.
  TooOld(found: Version)
  /// Not a version this reads.
  Unreadable(output: String)
}

/// A jj version: `pre` is the part after `-`, empty for a release. Build
/// metadata after `+` is dropped, as semantic versioning ignores it.
pub type Version {
  Version(major: Int, minor: Int, patch: Int, pre: String)
}

/// Whether `output`, what `jj --version` printed, is a jj that can verify a
/// clean checkout. Versions order as semantic versions do: a prerelease
/// (`0.46.0-rc.1`), or a development build, which jj prints with a commit
/// after a `-` (`0.46.0-0123abcd`), is older than its release. So a build
/// from the 0.46 release's own commit is refused, and one made after a
/// later version is in the tree is not.
@internal
pub fn check_version(output: String) -> VersionCheck {
  case parse_version(output) {
    Error(Nil) -> Unreadable(output)
    Ok(found) -> {
      let Version(major, minor, patch, pre) = found
      let #(least_major, least_minor) = verifying_jj
      let release = #(major, minor, patch)
      let least = #(least_major, least_minor, 0)
      case compare_triple(release, least), pre {
        order.Gt, _ | order.Eq, "" -> Supported(found)
        _, _ -> TooOld(found)
      }
    }
  }
}

fn compare_triple(
  left: #(Int, Int, Int),
  right: #(Int, Int, Int),
) -> order.Order {
  int.compare(left.0, right.0)
  |> order.lazy_break_tie(fn() { int.compare(left.1, right.1) })
  |> order.lazy_break_tie(fn() { int.compare(left.2, right.2) })
}

fn verifying_version(
  run: Runner,
  name: String,
  path: String,
) -> Result(Nil, String) {
  let found =
    worktree.exec(run, "jj", ["--version"], path, 5000)
    |> result.unwrap("")
    |> string.trim
  case check_version(found) {
    Supported(_) -> Ok(Nil)
    _ ->
      Error(
        "jj "
        <> int.to_string(verifying_jj.0)
        <> "."
        <> int.to_string(verifying_jj.1)
        <> ".0 or newer is needed to confirm jj worktree '"
        <> name
        <> "' has no changes (found "
        <> case found {
          "" -> "no jj version"
          _ -> found
        }
        <> "); upgrade jj, or pass force=True to discard the checkout",
      )
  }
}

/// The version in `jj --version`'s output, as `jj 0.46.0`, `jj 0.46.0-rc.1`,
/// or `jj 0.46+build`; a missing patch is 0.
fn parse_version(output: String) -> Result(Version, Nil) {
  case string.split(string.trim(output), " ") {
    ["jj", text, ..] -> {
      let text = case string.split_once(text, "+") {
        Ok(#(version, _build)) -> version
        Error(Nil) -> text
      }
      let #(numbers, pre) = case string.split_once(text, "-") {
        Ok(#(numbers, pre)) -> #(numbers, pre)
        Error(Nil) -> #(text, "")
      }
      use parts <- result.try(list.try_map(
        string.split(numbers, "."),
        parse_part,
      ))
      case parts, pre {
        _, "" if text != numbers -> Error(Nil)
        [major, minor], _ -> Ok(Version(major, minor, 0, pre))
        [major, minor, patch], _ -> Ok(Version(major, minor, patch, pre))
        _, _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn parse_part(text: String) -> Result(Int, Nil) {
  case int.parse(text) {
    Ok(value) if value >= 0 -> Ok(value)
    _ -> Error(Nil)
  }
}

fn tracked_files(
  run: Runner,
  name: String,
  path: String,
) -> Result(List(Tracked), String) {
  use listed <- result.try(
    jj_read(
      run,
      ["file", "list", "-r", "@", "-T", tracked_listing],
      ["--"],
      path,
      10_000,
    )
    |> result.map_error(fn(err_msg) {
      "could not inspect tracked files in jj workspace '"
      <> name
      <> "': "
      <> err_msg
    }),
  )
  string.split(listed, "\u{0000}")
  |> list.filter(fn(record) { string.trim(record) != "" })
  |> list.try_map(fn(record) {
    case string.split(record, "\t") {
      [kind, executable, id, ..rest] if rest != [] ->
        Ok(Tracked(string.join(rest, "\t"), kind, executable == "true", id))
      _ -> Error("unexpected jj file list entry in workspace '" <> name <> "'")
    }
  })
  |> result.map(
    list.sort(_, fn(left, right) { string.compare(left.path, right.path) }),
  )
}

/// Whether the repository stores its objects in git, so a recorded object
/// id is the git blob id of a file's contents or a link's target.
fn git_store(path: String) -> Bool {
  {
    use store <- result.try(store_path(path) |> result.replace_error(Nil))
    read_text(worktree.join_path(store, "store/type"))
  }
  |> result.map(string.trim)
  == Ok("git")
}

fn matches_disk(
  run: Runner,
  name: String,
  path: String,
  git: Bool,
  entry: Tracked,
) -> Result(Nil, String) {
  let full = worktree.join_path(path, entry.path)
  let dirty = Error(dirty_message(name))
  case entry.kind, worktree.disk_entry(full) {
    "file", Ok(worktree.DiskFile(executable))
      if executable == entry.executable
    -> matches_disk_file(run, name, path, full, git, entry, dirty)
    "symlink", Ok(worktree.DiskLink(target)) if git ->
      check_blob_hash(target, entry.id, dirty)
    // Only a git store names a link's target by a hash this side can
    // check; jj cannot print one. Anything else, a conflict or a
    // submodule, is not a plain checkout either.
    _, _ -> dirty
  }
}

fn matches_disk_file(
  run: Runner,
  name: String,
  path: String,
  full: String,
  git: Bool,
  entry: Tracked,
  dirty: Result(Nil, String),
) -> Result(Nil, String) {
  case worktree.read_bytes(full) {
    Error(Nil) -> dirty
    Ok(bytes) if git -> check_blob_hash(bytes, entry.id, dirty)
    Ok(bytes) -> {
      use committed <- result.try(
        jj_read(
          run,
          ["file", "show", "-r", "@"],
          ["--", root_file_fileset(entry.path)],
          path,
          10_000,
        )
        |> result.map_error(fn(err_msg) {
          "could not verify committed file '"
          <> entry.path
          <> "' in jj workspace '"
          <> name
          <> "': "
          <> err_msg
        }),
      )
      case bit_array.from_string(committed) == bytes {
        True -> Ok(Nil)
        False -> dirty
      }
    }
  }
}

fn check_blob_hash(
  bytes: BitArray,
  expected_id: String,
  dirty: Result(Nil, String),
) -> Result(Nil, String) {
  use <- bool.guard(
    when: worktree.git_blob_sha1(bytes) == expected_id,
    return: Ok(Nil),
  )
  dirty
}

fn root_file_fileset(rel: String) -> String {
  let escaped =
    rel
    |> string.replace("\\", "\\\\")
    |> string.replace("\"", "\\\"")
  "root-file:\"" <> escaped <> "\""
}

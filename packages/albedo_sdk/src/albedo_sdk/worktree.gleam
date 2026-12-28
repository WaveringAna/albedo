//// Worktrees: isolated version-control checkouts a session or agent works
//// in. This module is the contract between the host's worktree service and
//// the extensions around it: the provider a version-control extension
//// contributes (`extension.WorktreePlugin`), the `Worktree` record, the
//// `worktrees` capability through which extensions create, find and remove
//// worktrees, the `Origins` reads that linked workspace groups take, and
//// path, file and command helpers for providers.
////
//// The host owns the rest (core's `harness/worktree`): the `worktrees`
//// table, where checkouts go under albedo's home, naming, which provider
//// claims a directory, and which session occupies a worktree. It hands
//// each provider callback the runner it runs commands through.

import albedo_bytes/scalars
import albedo_file
import albedo_file/info
import albedo_protect
import albedo_sdk/local_command
import albedo_sdk/location
import albedo_sdk/storage
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// A repository a provider claims for a directory.
pub type Repo {
  Repo(
    kind: String,
    /// main checkout, never a secondary worktree dir.
    root: String,
    checkout: String,
    subdir: String,
  )
}

/// A worktree as the version-control tool lists it.
pub type VcsEntry {
  VcsEntry(
    name: String,
    /// git records the path, jj leaves it None.
    path: Option(String),
    revision: Option(String),
    branch: Option(String),
  )
}

/// What a provider creates: a checkout at `path` named `name`.
pub type CreateSpec {
  CreateSpec(
    path: String,
    name: String,
    revision: Option(String),
    branch: Option(String),
  )
}

/// A version-control extension's worktrees. The host calls each callback
/// with the runner the provider runs its commands through.
pub type Provider {
  Provider(
    kind: String,
    detect: fn(local_command.Runner, String) -> Option(Repo),
    create: fn(local_command.Runner, Repo, CreateSpec) ->
      Result(#(Option(String), Option(String)), String),
    list: fn(local_command.Runner, Repo) -> Result(List(VcsEntry), String),
    /// Removes the checkout `name` at `path`, with `force` or not. Unless
    /// the provider answers `Elsewhere`, the host then deletes `path` if it is
    /// still the directory it found before the call (`delete_verified`); a
    /// path that was absent then is never deleted.
    remove: fn(local_command.Runner, Repo, String, String, Bool) ->
      Result(Nil, RemoveError),
    /// Makes a repository of a directory that no provider claims, with its
    /// files in a first commit, so a worktree of it can be made. `None` when
    /// the tool has no such step.
    adopt: Option(fn(local_command.Runner, String) -> Result(Nil, String)),
  )
}

/// Why a provider did not remove a checkout.
pub type RemoveError {
  /// A check refused, or a command failed. `force` removes the checkout
  /// anyway.
  Unclean(String)
  /// `path` is not confirmed to be the checkout `name` names now: it was
  /// renamed, replaced by another repository's checkout, or what it is could
  /// not be read. Nothing removes it, `force` included, because the directory
  /// may be another checkout's.
  Elsewhere(String)
}

pub type Worktree {
  Worktree(
    id: String,
    name: String,
    path: String,
    workspace: String,
    repo: String,
    origin: String,
    kind: String,
    revision: Option(String),
    branch: Option(String),
    session: Option(String),
    exists: Bool,
  )
}

/// A worktree to create: of the repository enclosing `origin`, with an
/// optional name, revision, branch, and provider `kind` (`git`, `jj`, ...;
/// any enabled provider when `None`), recorded as made by `created_by`.
pub type Request {
  Request(
    origin: String,
    name: Option(String),
    revision: Option(String),
    branch: Option(String),
    kind: Option(String),
    created_by: Option(String),
  )
}

/// The `worktrees` capability: the host's worktree service over the
/// session's enabled providers. Every function takes the calling
/// extension's storage handle. A worktree names the session that works in
/// it, so the reads that answer one, or a session found in one, need
/// `Sessions` as well, as `capability.functions` lists them.
pub type Worktrees {
  Worktrees(
    /// A new worktree under albedo's home, recorded with the directory it
    /// was made from as its origin.
    create: fn(storage.Storage, Request) -> Result(Worktree, String),
    /// A new worktree for an agent of this name, which the session (the
    /// last argument) makes, from the directory (the second argument). A
    /// taken name gets a suffix. A directory outside any repository becomes
    /// one first (`Provider.adopt`).
    create_for_agent: fn(storage.Storage, String, String, String) ->
      Result(Worktree, String),
    /// Record that a session (the last argument) works in the worktree
    /// whose id is the second argument.
    attach_session: fn(storage.Storage, String, String) -> Result(Nil, String),
    /// The worktree an id, name, path, or workspace names, looked up from
    /// the directory (the second argument).
    get: fn(storage.Storage, String, String) -> Result(Worktree, String),
    /// The worktree a session (the second argument) works in, recorded or
    /// containing its workspace (the third). `None` too when the caller does
    /// not declare `Sessions`.
    for_session: fn(storage.Storage, String, String) -> Option(Worktree),
    /// The worktrees of the repository enclosing the directory (the second
    /// argument), or of a repository path given as the third, or of every
    /// repository when the last is `True`.
    list: fn(storage.Storage, String, Option(String), Bool) ->
      Result(List(Worktree), String),
    /// Remove the worktree a target names, looked up from the directory
    /// (the second argument): its checkout, then its record, in the
    /// transaction where every declared extension follows the removal
    /// (`follow.WorktreeRemoved`). It refuses while a session in it is
    /// running unless `force` (the last argument).
    remove: fn(storage.Storage, String, String, Bool) -> Result(Bool, String),
    /// The session running in a worktree, if any. `None` too when the
    /// caller does not declare `Sessions`.
    running_occupant: fn(storage.Storage, Worktree) -> Option(String),
    /// Batched `for_session` over `#(session, cwd)` pairs, keyed by session ID.
    /// Returns an empty dict when the caller does not declare `Sessions`.
    for_sessions: fn(storage.Storage, List(#(String, String))) ->
      Dict(String, Worktree),
  )
}

/// The host's reads of its worktree records that a linked workspace group
/// takes (`sdk/links`), on the caller's connection. Neither answers a
/// session, so any extension reads them.
pub type Origins {
  Origins(
    /// The workspace the worktree containing a workspace was made from, or
    /// the workspace itself when no worktree contains it.
    origin: fn(sqlight.Connection, String) -> String,
    /// The workspaces of the worktrees made from an origin, oldest first.
    made_from: fn(sqlight.Connection, String) -> List(String),
  )
}

/// Origins for a workspace that no worktree contains: the workspace is its
/// own origin and nothing was made from it.
pub fn no_origins() -> Origins {
  Origins(origin: fn(_, workspace) { workspace }, made_from: fn(_, _) { [] })
}

pub fn to_json(wt: Worktree) -> Json {
  json.object([
    #("id", json.string(wt.id)),
    #("name", json.string(wt.name)),
    #("path", json.string(wt.path)),
    #("workspace", json.string(wt.workspace)),
    #("repo", json.string(wt.repo)),
    #("origin", json.string(wt.origin)),
    #("kind", json.string(wt.kind)),
    #("revision", json.nullable(wt.revision, json.string)),
    #("branch", json.nullable(wt.branch, json.string)),
    #("session", json.nullable(wt.session, json.string)),
    #("exists", json.bool(wt.exists)),
  ])
}

pub fn join_path(base: String, child: String) -> String {
  case base, child {
    _, "" -> base
    "/", _ -> "/" <> child
    _, _ -> base <> "/" <> child
  }
}

/// `dir` relative to `checkout_root`, or `""` when it is the root or
/// outside it. Both are normalized lexically.
pub fn relative_subdir(checkout_root: String, dir: String) -> String {
  let root = location.normalise_absolute_path(checkout_root)
  let target = location.normalise_absolute_path(dir)
  case target == root {
    True -> ""
    False ->
      case root {
        "/" -> scalars.drop(target, 1)
        _ ->
          case string.starts_with(target, root <> "/") {
            True -> scalars.drop(target, scalars.length(root) + 1)
            False -> ""
          }
      }
  }
}

pub fn parent_dir(dir: String) -> Option(String) {
  case dir, list.reverse(string.split(dir, "/")) {
    "/", _ -> None
    _, [_, ""] -> Some("/")
    _, [_, ..rest] -> Some(rest |> list.reverse |> string.join("/"))
    _, [] -> None
  }
}

/// The nearest directory from `dir` up whose marker exists.
pub fn find_checkout(
  dir: String,
  marker_exists: fn(String) -> Bool,
) -> Option(String) {
  case marker_exists(dir), parent_dir(dir) {
    True, _ -> Some(dir)
    False, Some(parent) -> find_checkout(parent, marker_exists)
    False, None -> None
  }
}

pub fn present(value: Option(String)) -> Option(String) {
  case option.map(value, string.trim) {
    Some("") -> None
    other -> other
  }
}

pub fn strip_suffix(text: String, suffix: String) -> Option(String) {
  use <- bool.guard(when: !string.ends_with(text, suffix), return: None)
  Some(scalars.take(text, scalars.length(text) - scalars.length(suffix)))
}

/// Commands run here may print a lot. Output past this many bytes is dropped.
const output_cap = 1_048_576

/// Stdout and stderr of `program`, run through `run`, once it exits 0
/// within `timeout_ms`, else why not: its trimmed output, or its exit status
/// when it printed nothing. Output past the cap is an error, whatever the
/// status: what was cut off could have said anything.
pub fn exec(
  run: local_command.Runner,
  program: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case
    run(local_command.Command(
      program:,
      args:,
      cwd:,
      timeout_ms:,
      merge_stderr: True,
      cap: output_cap,
    ))
  {
    Error(Nil) -> Error(program <> " is not installed or not on PATH")
    Ok(local_command.Exited(0, output)) -> Ok(output)
    Ok(local_command.Exited(status, output)) ->
      case string.trim(output) {
        "" -> Error("exited with status " <> int.to_string(status))
        trimmed -> Error(trimmed)
      }
    Ok(local_command.Truncated(..)) ->
      Error(
        program
        <> " printed more than "
        <> int.to_string(output_cap)
        <> " bytes, so its output is incomplete",
      )
    Ok(local_command.TimedOut) -> Error("command timed out")
    Ok(local_command.Failed(reason)) -> Error(reason)
  }
}

pub fn is_dir(path: String) -> Bool {
  albedo_file.is_directory(path)
}

pub fn is_file(path: String) -> Bool {
  albedo_file.is_regular(path)
}

/// A file's contents when it reads and is UTF-8 text.
pub fn read_file(path: String) -> Result(String, Nil) {
  use bytes <- result.try(albedo_file.read(path))
  bit_array.to_string(bytes)
}

/// A file's raw bytes.
pub fn read_bytes(path: String) -> Result(BitArray, Nil) {
  albedo_file.read(path)
}

/// The bytes of `path` when it is a regular file of at most `limit` bytes,
/// checked before it is opened, so a FIFO or device there is never read.
pub fn read_regular(path: String, limit: Int) -> Result(BitArray, Nil) {
  case info.read(path) {
    Ok(found) if found.kind == info.Regular && found.size <= limit ->
      albedo_file.read(path)
    _ -> Error(Nil)
  }
}

/// Git blob object SHA-1 of `bytes`, as lowercase hex.
pub fn git_blob_sha1(bytes: BitArray) -> String {
  let header = "blob " <> int.to_string(bit_array.byte_size(bytes))
  crypto.hash(crypto.Sha1, <<header:utf8, 0, bytes:bits>>)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// Recursively list `/`-joined relative paths of every entry under `root`
/// that is not a directory: files, symbolic links, and special files such as
/// FIFOs and sockets, so a caller comparing them with what a commit tracks
/// accounts for each. Skips entries in `skip_top` at depth 0 and follows no
/// symbolic link.
pub fn walk_files(
  root: String,
  skip_top: List(String),
) -> Result(List(String), String) {
  walk_dir(root, "", skip_top, True, [])
  |> result.map(list.sort(_, string.compare))
}

fn walk_dir(
  dir: String,
  prefix: String,
  skip_top: List(String),
  is_top: Bool,
  acc: List(String),
) -> Result(List(String), String) {
  use names <- result.try(list_names(dir))
  list.try_fold(names, acc, fn(acc, name) {
    walk_entry(dir, prefix, skip_top, is_top, acc, name)
  })
}

fn walk_entry(
  dir: String,
  prefix: String,
  skip_top: List(String),
  is_top: Bool,
  acc: List(String),
  name: String,
) -> Result(List(String), String) {
  use <- bool.guard(
    when: is_top && list.contains(skip_top, name),
    return: Ok(acc),
  )
  let full = join_path(dir, name)
  let rel = case prefix {
    "" -> name
    _ -> prefix <> "/" <> name
  }
  case info.read_link(full) {
    Ok(entry) ->
      case entry.kind {
        info.Directory -> walk_dir(full, rel, [], False, acc)
        info.Regular | info.Symlink | info.Device | info.Other ->
          Ok([rel, ..acc])
      }
    Error(info.Missing) -> Ok(acc)
    Error(info.Unreadable(code)) -> Error(albedo_file.describe(code))
  }
}

/// Every name in `dir`. A name that is not valid in the file name encoding
/// is an error rather than skipped, as OTP's `list_dir` would skip it: a
/// caller comparing a directory with what a commit tracks must see it.
fn list_names(dir: String) -> Result(List(String), String) {
  case info.list_strict(dir) {
    Ok(names) -> Ok(names)
    Error(info.Unreadable(reason)) ->
      case reason == atom.create("eilseq") {
        True ->
          Error(
            dir
            <> " holds a file name that is not valid UTF-8, which this check cannot compare",
          )
        False -> Error(albedo_file.describe(reason) <> ": " <> dir)
      }
    Error(err) -> Error(albedo_file.describe(info.reason(err)) <> ": " <> dir)
  }
}

/// Which directory a path is, by device and inode, so a directory checked
/// once can be told from one put in its place since.
pub type Identity {
  Identity(major: Int, minor: Int, inode: Int)
}

/// The directory `path` itself names: `None` only when nothing is there
/// (`enoent`). A symbolic link or file in its place, or a path that cannot
/// be inspected, is an error, never absence.
pub fn dir_identity(path: String) -> Result(Option(Identity), String) {
  case info.read_link(path) {
    Ok(found) if found.kind == info.Directory -> Ok(Some(identity(found)))
    Ok(_) -> Error(path <> " is not a directory")
    Error(info.Missing) -> Ok(None)
    Error(info.Unreadable(code)) ->
      Error("cannot inspect " <> path <> ": " <> albedo_file.describe(code))
  }
}

/// What `path` resolves to, following symbolic links and `..` as the file
/// system does, of any kind.
pub fn resolved_identity(path: String) -> Result(Identity, Nil) {
  info.read(path) |> result.map(identity) |> result.replace_error(Nil)
}

fn identity(found: info.Info) -> Identity {
  Identity(found.major_device, found.minor_device, found.inode)
}

/// Delete the directory at `path` only if it is still `expected`. It is first
/// renamed to a private name beside it, so what is checked is what is
/// deleted: a directory put at `path` after the rename is untouched, and one
/// put there before it fails the check and is renamed back. A deletion that
/// fails part way, as on a read-only subdirectory, renames what remains back
/// to `path` too, so a retry finds it where it was. Only when that rename
/// fails does anything stay under the private name, which the error names
/// and `set_aside` finds. Nothing at `path` is success. A swap and a swap
/// back between a caller's checks and this call goes unseen; OTP has no
/// `openat` to hold the directory open.
pub fn delete_verified(
  path: String,
  expected: Identity,
) -> Result(Nil, String) {
  remove_verified(path, expected, delete_tree)
}

/// As delete_verified, but let a cache owner check and remove only the
/// entries it recognized. The callback runs on the private name after the
/// identity check. On refusal or a crash, restore the directory.
pub fn remove_verified(
  path: String,
  expected: Identity,
  remove: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  let held = quarantine_path(path)
  case albedo_file.move(path, held) {
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False ->
          Error(
            "could not set "
            <> path
            <> " aside: "
            <> albedo_file.describe(reason),
          )
      }
    Ok(Nil) ->
      case dir_identity(held) {
        Ok(Some(found)) if found == expected ->
          case albedo_protect.guarded(fn() { remove(held) }) {
            Ok(Nil) -> Ok(Nil)
            Error(reason) ->
              case restore(held, path) {
                Ok(Nil) ->
                  Error(
                    "could not delete "
                    <> path
                    <> ": "
                    <> reason
                    <> "; what remains is still there",
                  )
                Error(_) ->
                  Error(
                    "could not delete "
                    <> path
                    <> ": "
                    <> reason
                    <> "; what remains is at "
                    <> held,
                  )
              }
          }
        _ ->
          case restore(held, path) {
            Ok(Nil) ->
              Error(path <> " changed after it was checked; it was not deleted")
            Error(_) ->
              Error(
                path
                <> " changed after it was checked; it was not deleted and is now at "
                <> held,
              )
          }
      }
  }
}

// A new build may have recreated even an empty directory at the original
// path. Leave it alone and report the private name to the caller.
fn restore(held: String, path: String) -> Result(Nil, Nil) {
  case dir_identity(path) {
    Ok(None) -> albedo_file.move(held, path) |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

fn quarantine_path(path: String) -> String {
  let suffix =
    crypto.strong_random_bytes(8) |> bit_array.base16_encode |> string.lowercase
  quarantine_prefix(path) <> suffix
}

fn quarantine_prefix(path: String) -> String {
  case parent_dir(path) {
    Some(parent) -> join_path(parent, "." <> base_name(path) <> ".removing-")
    None -> path <> ".removing-"
  }
}

/// What `delete_verified` set aside for `path` and could neither delete nor
/// rename back: the private names beside it. A caller keeps its record of
/// `path` while any remain, so the files are never left unrecorded.
pub fn set_aside(path: String) -> Result(List(String), String) {
  let prefix = quarantine_prefix(path)
  case parent_dir(prefix) {
    None -> Ok([])
    Some(parent) -> {
      use there <- result.try(dir_identity(parent))
      case there {
        None -> Ok([])
        Some(_) ->
          list_names(parent)
          |> result.map(fn(names) {
            names
            |> list.map(join_path(parent, _))
            |> list.filter(string.starts_with(_, prefix))
          })
      }
    }
  }
}

fn base_name(path: String) -> String {
  string.split(path, "/") |> list.last |> result.unwrap(path)
}

/// Undo a checkout a creation made at `path` when it cannot be kept: after
/// the provider's forced removal, unless it answers that the directory now
/// belongs elsewhere, delete it if it is still the directory the creation
/// made (`made`). An unknown `made` deletes nothing.
pub fn discard_created(
  removed: Result(Nil, RemoveError),
  path: String,
  made: Result(Option(Identity), String),
) -> Nil {
  case removed, made {
    Error(Elsewhere(_)), _ -> Nil
    _, Ok(Some(expected)) -> {
      let _deleted = delete_verified(path, expected)
      Nil
    }
    _, _ -> Nil
  }
}

/// What `path` itself is, or `None` when nothing is there (`enoent`); any
/// other failure to inspect it is an error, never absence.
pub fn lookup(path: String) -> Result(Option(DiskEntry), String) {
  case info.read_link(path) {
    Error(info.Missing) -> Ok(None)
    Error(info.Unreadable(code)) ->
      Error("cannot inspect " <> path <> ": " <> albedo_file.describe(code))
    Ok(_) ->
      disk_entry(path)
      |> result.map(Some)
      |> result.replace_error("cannot inspect " <> path)
  }
}

/// What a checkout holds at a path, read without following a symbolic link.
pub type DiskEntry {
  /// A regular file, and whether any of its execute bits is set.
  DiskFile(executable: Bool)
  /// A symbolic link and the raw bytes of its target.
  DiskLink(target: BitArray)
  /// A directory, a device, or anything else.
  DiskOther
}

/// What `path` itself is, for comparing a checkout with what its commit
/// records: a file's execute bit, a link's target.
pub fn disk_entry(path: String) -> Result(DiskEntry, Nil) {
  case info.read_link(path) {
    Ok(found) ->
      case found.kind {
        info.Regular -> Ok(DiskFile(int.bitwise_and(found.mode, 0o111) != 0))
        info.Symlink -> link_target(path) |> result.map(DiskLink)
        info.Directory | info.Device | info.Other -> Ok(DiskOther)
      }
    Error(_) -> Error(Nil)
  }
}

fn link_target(path: String) -> Result(BitArray, Nil) {
  albedo_file.read_link_bytes(path) |> result.replace_error(Nil)
}

/// Whether `left` and `right` name one directory: the same path, or the
/// same device and inode, so a home reached through a symbolic link still
/// matches the resolved root a version-control tool reports.
pub fn same_dir(left: String, right: String) -> Bool {
  left == right
  || case info.read(left), info.read(right) {
    Ok(a), Ok(b) ->
      a.kind == info.Directory
      && a.inode == b.inode
      && a.major_device == b.major_device
      && a.minor_device == b.minor_device
    _, _ -> False
  }
}

/// Create `dir` and every missing parent.
pub fn ensure_dir(dir: String) -> Result(Nil, String) {
  albedo_file.make_parent(albedo_file.join(dir, "x"))
  |> result.map_error(fn(err) { albedo_file.describe(err.reason) })
}

/// Delete `dir` and everything under it. Nothing there already is success.
pub fn delete_tree(dir: String) -> Result(Nil, String) {
  use <- bool.guard(when: !albedo_file.is_file(dir), return: Ok(Nil))
  case albedo_file.delete_tree(dir) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error(albedo_file.describe(reason))
      }
  }
}

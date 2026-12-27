//// A checkout's changes behind `GET /sessions/{id}/changes`: every file the
//// working copy changes against a base, with its unified diff, read on the
//// machine the workspace is on. Nothing here writes: git runs with
//// `--no-optional-locks`, jj with `--ignore-working-copy`.
////
//// A git checkout, and a jj one colocated with git, are answered by git,
//// which sees the working tree as it is now: for jj, `@-` (or the fork point
//// with `trunk()`) is resolved by jj and diffed by git against the files on
//// disk, so edits jj has not snapshotted yet show too. A jj checkout without
//// git is answered by `jj diff`, as fresh as the last jj command.
////
//// The commands run in batches (`run_all` here, one gather over
//// ssh for a remote host): facts and the base first, then the diff and the
//// untracked files.

import albedo/platform/host/disk
import albedo/workspace/folders
import albedo/workspace/ssh
import albedo/workspace/vcs
import albedo_bytes/scalars
import albedo_clock
import albedo_file
import albedo_ports
import albedo_ports/subprocess
import albedo_sdk/location
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

pub type Base {
  /// The working copy against HEAD (git) or `@-` (jj).
  Uncommitted
  /// The working copy against where it forked from upstream or `trunk()`.
  Upstream
}

pub type Status {
  Modified
  Added
  Deleted
  Renamed
  Untracked
}

/// Why a file's diff is left out.
pub type Omitted {
  /// Binary, or text that is not UTF-8.
  Binary
  /// Over `file_limit`.
  TooLarge
  /// Past `budget`, with every file after it.
  OverBudget
}

pub type FileChange {
  FileChange(
    path: String,
    old_path: Option(String),
    status: Status,
    added: Int,
    removed: Int,
    binary: Bool,
    diff: Result(String, Omitted),
  )
}

pub type Changes {
  Changes(
    /// "git" or "jj".
    kind: String,
    /// Spelled as the workspace is, host-prefixed when remote.
    root: String,
    head: Option(String),
    branch: Option(String),
    base: Base,
    /// What the working copy was compared to: HEAD, @-, origin/main, trunk().
    label: String,
    commit: Option(String),
    files: List(FileChange),
    /// More files changed than are listed.
    truncated: Bool,
  )
}

pub type Failure {
  NotARepository(detail: String)
  NoUpstream(detail: String)
  TimedOut(detail: String)
  /// git or jj failed, or is not installed.
  CommandFailed(detail: String)
  /// The workspace is missing, or its host could not be asked.
  Unavailable(folders.Failure)
}

/// The largest diff a file shows.
const file_limit = 262_144

/// How many JSON-encoded diff bytes one answer carries.
pub const budget = 786_432

/// The most files one answer lists.
const max_files = 1000

/// Every command of one answer finishes within this, a diff of a large
/// working tree included.
const deadline_ms = 15_000

/// Stdout kept of one command: past it the patch is cut, and files whose
/// diff it lost are left out as over budget.
const stdout_cap = 4_194_304

/// Untracked bytes read in full for one answer; past it a file is only
/// sniffed for binary content.
const head_budget = 1_048_576

/// What one command did: its exit status and stdout, cut at `stdout_cap`.
type Ran {
  Ran(status: Int, stdout: BitArray, truncated: Bool)
}

type RunError {
  Missing
  Late
}

/// An untracked file: its size, line count and first bytes (all of them
/// when it was read in full).
type Head {
  Head(size: Int, lines: Int, bytes: BitArray)
}

type Batch =
  #(List(Result(Ran, RunError)), List(Result(Head, Nil)))

/// Where the commands run.
type Runner {
  Runner(
    /// The checkout enclosing the directory, and whether a jj one is
    /// colocated with git.
    find: fn(String) -> Result(Option(#(vcs.Checkout, Bool)), Failure),
    /// Commands (argv lists) run at the root, and untracked files read there.
    batch: fn(String, List(List(String)), List(String), Int) ->
      Result(Batch, Failure),
    show: fn(String) -> String,
  )
}

/// The changes of the checkout `workspace` is in, against `base`.
pub fn read(
  workspace: location.Location,
  base: Base,
) -> Result(Changes, Failure) {
  use #(runner, dir) <- result.try(runner(workspace))
  use found <- result.try(runner.find(dir))
  use #(checkout, colocated) <- result.try(option.to_result(
    found,
    NotARepository(runner.show(dir) <> " is not in a git or jj checkout"),
  ))
  let started = albedo_clock.monotonic_ms()
  let left = fn() { deadline_ms - { albedo_clock.monotonic_ms() - started } }
  let batch = fn(commands, reads) {
    case left() {
      remaining if remaining > 0 ->
        runner.batch(checkout.root, commands, reads, remaining)
      _ -> Error(TimedOut(deadline_failure()))
    }
  }
  case checkout, colocated {
    vcs.GitCheckout(root), _ -> git_changes(runner, batch, root, base)
    vcs.JjCheckout(root), True -> colocated_changes(runner, batch, root, base)
    vcs.JjCheckout(root), False -> jj_changes(runner, batch, root, base)
  }
  |> result.map(fn(changes) { spend(changes, budget) })
}

fn deadline_failure() -> String {
  "the diff missed its " <> int.to_string(deadline_ms / 1000) <> " s deadline"
}

/// Applies the budget again, smaller, to answer within a response limit.
pub fn spend(changes: Changes, budget: Int) -> Changes {
  let #(_, files) =
    list.map_fold(changes.files, Some(budget), fn(left, file) {
      case file.diff, left {
        Ok(diff), Some(left) -> {
          let size = string.code_unit_size(json.to_string(json.string(diff)))
          case size <= left {
            True -> #(Some(left - size), file)
            False -> #(None, FileChange(..file, diff: Error(OverBudget)))
          }
        }
        Ok(_), None -> #(None, FileChange(..file, diff: Error(OverBudget)))
        Error(_), _ -> #(left, file)
      }
    })
  Changes(..changes, files:)
}

type Run =
  fn(List(List(String)), List(String)) -> Result(Batch, Failure)

// git ---------------------------------------------------------------------

const git = ["git", "-c", "core.quotepath=false", "--no-optional-locks"]

const status_args = [
  "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all",
]

/// The upstream candidates, in order: the branch's upstream, then
/// origin/HEAD, then origin/main.
const upstreams = ["@{upstream}", "origin/HEAD", "origin/main"]

/// The empty tree's id, the base of an unborn HEAD and of jj's root.
const empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

fn git_changes(
  runner: Runner,
  batch: Run,
  root: String,
  base: Base,
) -> Result(Changes, Failure) {
  let merge_bases =
    list.map(upstreams, fn(upstream) {
      list.append(git, ["merge-base", "HEAD", upstream])
    })
  let commands = case base {
    Uncommitted -> [list.append(git, status_args)]
    Upstream -> [
      list.append(git, status_args),
      list.append(git, ["rev-parse", "--abbrev-ref", "origin/HEAD"]),
      ..merge_bases
    ]
  }
  use #(outputs, _) <- result.try(batch(commands, []))
  use status <- result.try(case outputs {
    [first, ..] -> succeeded(first, "git status") |> result.map(parse_status)
    [] -> Error(CommandFailed("git status did not run"))
  })
  use #(label, against, commit) <- result.try(case base, outputs {
    Uncommitted, _ ->
      Ok(case status.oid {
        Some(oid) -> #("HEAD", "HEAD", Some(short(oid)))
        None -> #("HEAD", empty_tree, None)
      })
    Upstream, [_, origin_head, ..candidates] -> {
      let labels = [
        option.unwrap(status.upstream, "@{upstream}"),
        stdout_text(origin_head)
          |> result.map(string.trim)
          |> result.unwrap("origin/HEAD"),
        "origin/main",
      ]
      list.zip(labels, candidates)
      |> list.find_map(fn(candidate) {
        stdout_text(candidate.1)
        |> result.map(fn(out) {
          let commit = string.trim(out)
          #(candidate.0, commit, Some(short(commit)))
        })
      })
      |> result.replace_error(NoUpstream(
        runner.show(root)
        <> " has no upstream, origin/HEAD or origin/main that shares history with HEAD",
      ))
    }
    Upstream, _ -> Error(CommandFailed("git merge-base did not run"))
  })
  use files <- result.try(diff_against(
    batch,
    against,
    status.untracked,
    Untracked,
  ))
  Ok(Changes(
    kind: "git",
    root: runner.show(root),
    head: option.map(status.oid, short),
    branch: status.branch,
    base:,
    label:,
    commit:,
    files: files.0,
    truncated: files.1,
  ))
}

/// The working tree against `against` and the untracked files, as `status`
/// for those: sorted, capped, whether any were left out.
fn diff_against(
  batch: Run,
  against: String,
  untracked: List(String),
  untracked_status: Status,
) -> Result(#(List(FileChange), Bool), Failure) {
  let options = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M"]
  let more_untracked = list.length(untracked) > max_files
  let untracked = list.sort(untracked, string.compare) |> list.take(max_files)
  use #(outputs, heads) <- result.try(batch(
    [
      list.flatten([git, options, ["--raw", "--numstat", "-z", against, "--"]]),
      list.flatten([
        git,
        options,
        ["--src-prefix=a/", "--dst-prefix=b/", against, "--"],
      ]),
    ],
    untracked,
  ))
  use #(raw, patch) <- result.try(case outputs {
    [raw, patch] -> {
      use raw <- result.try(succeeded(raw, "git diff"))
      use patch <- result.try(ran(patch, "git diff"))
      exited(patch, "git diff") |> result.replace(#(raw, patch))
    }
    _ -> Error(CommandFailed("git diff did not run"))
  })
  let sections = sections(patch.stdout)
  let last = list.last(sections)
  let sections =
    list.filter_map(sections, fn(section) {
      bit_array.to_string(first_line(section.header))
      |> result.map(fn(line) { #(line, section) })
    })
    |> dict.from_list
  let tracked =
    list.map(raw_records(raw), fn(record) {
      let #(status, old_path, path, counts) = record
      let header =
        "diff --git "
        <> quote("a/" <> option.unwrap(old_path, path))
        <> " "
        <> quote("b/" <> path)
      let section = dict.get(sections, header)
      let cut = patch.truncated && section == last && result.is_ok(section)
      let #(diff, binary) = case section, counts {
        _, Error(Nil) -> #(Error(Binary), True)
        Error(Nil), _ -> #(Error(OverBudget), False)
        Ok(section), _ if cut -> #(
          Error(case bit_array.byte_size(section.text) > file_limit {
            True -> TooLarge
            False -> OverBudget
          }),
          section.binary,
        )
        Ok(section), _ -> shown(section.text, section.binary)
      }
      let #(added, removed) = result.unwrap(counts, #(0, 0))
      FileChange(path, old_path, status, added, removed, binary, diff)
    })
  let new =
    list.zip(untracked, heads)
    |> list.map(fn(pair) { new_file(pair.0, pair.1, untracked_status) })
  let all = list.append(tracked, new) |> list.sort(by_path)
  Ok(#(
    list.take(all, max_files),
    more_untracked || list.length(all) > max_files,
  ))
}

/// A diff as it travels: binary or not UTF-8 is left out, as is one over
/// `file_limit`.
fn shown(text: BitArray, binary: Bool) -> #(Result(String, Omitted), Bool) {
  use <- bool.guard(binary, #(Error(Binary), True))
  let size = bit_array.byte_size(text)
  let text = case bit_array.slice(text, size - 1, 1) {
    Ok(<<"\n">>) -> bit_array.slice(text, 0, size - 1) |> result.unwrap(text)
    _ -> text
  }
  case bit_array.to_string(text) {
    Error(Nil) -> #(Error(Binary), True)
    Ok(_) if size > file_limit -> #(Error(TooLarge), False)
    Ok(diff) -> #(Ok(diff), False)
  }
}

fn new_file(
  path: String,
  head: Result(Head, Nil),
  status: Status,
) -> FileChange {
  let change = fn(added, binary, diff) {
    FileChange(path, None, status, added, 0, binary, diff)
  }
  case head {
    Error(Nil) -> change(0, True, Error(Binary))
    Ok(Head(size, lines, bytes)) -> {
      let sniffed =
        bit_array.slice(bytes, 0, int.min(8000, bit_array.byte_size(bytes)))
      let binary =
        sniffed
        |> result.map(has_nul)
        |> result.unwrap(False)
      case binary, size > file_limit, bit_array.byte_size(bytes) < size {
        True, _, _ -> change(0, True, Error(Binary))
        False, True, _ -> change(lines, False, Error(TooLarge))
        False, False, True -> change(lines, False, Error(OverBudget))
        False, False, False -> new_text_file(path, status, lines, bytes)
      }
    }
  }
}

fn new_text_file(
  path: String,
  status: Status,
  lines: Int,
  bytes: BitArray,
) -> FileChange {
  case bit_array.to_string(bytes) {
    Ok(text) -> {
      let diff = added_diff(path, text, lines)
      case string.code_unit_size(diff) > file_limit {
        True -> FileChange(path, None, status, lines, 0, False, Error(TooLarge))
        False -> FileChange(path, None, status, lines, 0, False, Ok(diff))
      }
    }
    Error(Nil) -> FileChange(path, None, status, lines, 0, True, Error(Binary))
  }
}

/// A new file's text as git shows one.
fn added_diff(path: String, text: String, lines: Int) -> String {
  let header =
    "diff --git "
    <> quote("a/" <> path)
    <> " "
    <> quote("b/" <> path)
    <> "\nnew file mode 100644"
  use <- bool.guard(text == "", header)
  let body =
    string.split(text, "\n")
    |> fn(rows) {
      case string.ends_with(text, "\n") {
        True -> list.take(rows, list.length(rows) - 1)
        False -> rows
      }
    }
    |> list.map(fn(row) { "+" <> row })
    |> string.join("\n")
  let range = case lines {
    1 -> "1"
    _ -> "1," <> int.to_string(lines)
  }
  let ending = case string.ends_with(text, "\n") {
    True -> ""
    False -> "\n\\ No newline at end of file"
  }
  header
  <> "\n--- /dev/null\n+++ "
  <> quote("b/" <> path)
  <> "\n@@ -0,0 +"
  <> range
  <> " @@\n"
  <> body
  <> ending
}

fn has_nul(bytes: BitArray) -> Bool {
  case bytes {
    <<0, _:bits>> -> True
    <<_, rest:bits>> -> has_nul(rest)
    _ -> False
  }
}

fn by_path(a: FileChange, b: FileChange) -> order.Order {
  string.compare(a.path, b.path)
}

/// `--raw --numstat -z` output: per file its status, the path it was
/// renamed from, its path, and its counts (Error for binary).
fn raw_records(
  out: String,
) -> List(#(Status, Option(String), String, Result(#(Int, Int), Nil))) {
  let tokens = string.split(out, "\u{0}")
  let #(raw, numstat) = raw_tokens(tokens, [])
  list.zip(raw, numstat_tokens(numstat, []))
  |> list.map(fn(pair) {
    let #(#(status, old, path), counts) = pair
    #(status, old, path, counts)
  })
}

fn raw_tokens(
  tokens: List(String),
  found: List(#(Status, Option(String), String)),
) -> #(List(#(Status, Option(String), String)), List(String)) {
  case tokens {
    [":" <> meta, ..rest] -> {
      let letter =
        string.split(meta, " ")
        |> list.last
        |> result.unwrap("")
        |> string.first
      case letter, rest {
        Ok("R"), [old, new, ..rest] ->
          raw_tokens(rest, [#(Renamed, Some(old), new), ..found])
        Ok("C"), [_, new, ..rest] ->
          raw_tokens(rest, [#(Added, None, new), ..found])
        Ok("A"), [path, ..rest] ->
          raw_tokens(rest, [#(Added, None, path), ..found])
        Ok("D"), [path, ..rest] ->
          raw_tokens(rest, [#(Deleted, None, path), ..found])
        _, [path, ..rest] ->
          raw_tokens(rest, [#(Modified, None, path), ..found])
        _, [] -> #(list.reverse(found), [])
      }
    }
    _ -> #(list.reverse(found), tokens)
  }
}

fn numstat_tokens(
  tokens: List(String),
  found: List(Result(#(Int, Int), Nil)),
) -> List(Result(#(Int, Int), Nil)) {
  case tokens {
    [] | [""] -> list.reverse(found)
    [record, ..rest] -> {
      let counts = case string.split(record, "\t") {
        [added, removed, ..] ->
          case int.parse(added), int.parse(removed) {
            Ok(added), Ok(removed) -> Ok(#(added, removed))
            _, _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
      // A rename's paths follow as two more tokens.
      let rest = case string.ends_with(record, "\t"), rest {
        True, [_, _, ..rest] -> rest
        _, _ -> rest
      }
      numstat_tokens(rest, [counts, ..found])
    }
  }
}

type GitStatus {
  GitStatus(
    oid: Option(String),
    branch: Option(String),
    upstream: Option(String),
    untracked: List(String),
  )
}

fn parse_status(out: String) -> GitStatus {
  status_records(string.split(out, "\u{0}"), GitStatus(None, None, None, []))
}

fn status_records(records: List(String), status: GitStatus) -> GitStatus {
  case records {
    [] -> GitStatus(..status, untracked: list.reverse(status.untracked))
    ["# branch.oid (initial)", ..rest] -> status_records(rest, status)
    ["# branch.oid " <> oid, ..rest] ->
      status_records(rest, GitStatus(..status, oid: Some(oid)))
    ["# branch.head (detached)", ..rest] -> status_records(rest, status)
    ["# branch.head " <> name, ..rest] ->
      status_records(rest, GitStatus(..status, branch: Some(name)))
    ["# branch.upstream " <> name, ..rest] ->
      status_records(rest, GitStatus(..status, upstream: Some(name)))
    ["? " <> path, ..rest] ->
      status_records(
        rest,
        GitStatus(..status, untracked: [path, ..status.untracked]),
      )
    // A rename's original path is the next record.
    ["2 " <> _, _, ..rest] -> status_records(rest, status)
    [_, ..rest] -> status_records(rest, status)
  }
}

fn short(commit: String) -> String {
  scalars.take(commit, 7)
}

/// A path as git prints it in a header: C-quoted when it holds a quote, a
/// backslash or a control character (`core.quotepath=false` keeps the rest).
fn quote(path: String) -> String {
  let codepoints = string.to_utf_codepoints(path)
  use <- bool.guard(list.all(codepoints, is_plain_path_codepoint), path)
  "\"" <> string.concat(list.map(codepoints, escape_path_codepoint)) <> "\""
}

fn is_plain_path_codepoint(codepoint: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(codepoint)
  code >= 0x20 && code != 0x7f && code != 0x22 && code != 0x5c
}

fn escape_path_codepoint(codepoint: UtfCodepoint) -> String {
  let code = string.utf_codepoint_to_int(codepoint)
  case named_path_escape(code) {
    Ok(escaped) -> escaped
    Error(Nil) ->
      case code < 0x20 || code == 0x7f {
        True -> "\\" <> string.pad_start(int.to_base8(code), 3, "0")
        False -> string.from_utf_codepoints([codepoint])
      }
  }
}

fn named_path_escape(code: Int) -> Result(String, Nil) {
  case code {
    0x07 -> Ok("\\a")
    0x08 -> Ok("\\b")
    0x09 -> Ok("\\t")
    0x0a -> Ok("\\n")
    0x0b -> Ok("\\v")
    0x0c -> Ok("\\f")
    0x0d -> Ok("\\r")
    0x22 -> Ok("\\\"")
    0x5c -> Ok("\\\\")
    _ -> Error(Nil)
  }
}

// jj ----------------------------------------------------------------------

/// Per `@`: its change id and its parents' commit ids.
fn jj_at() -> List(String) {
  [
    "jj",
    "log",
    "-r",
    "@",
    "--no-graph",
    "-T",
    "change_id.shortest(4) ++ \"\\t\" ++ parents.map(|c| c.commit_id()).join(\",\") ++ \"\\n\"",
    ..vcs.jj_flags
  ]
}

const fork = "fork_point(trunk() | @)"

fn jj_fork() -> List(String) {
  [
    "jj",
    "log",
    "-r",
    fork,
    "--no-graph",
    "-T",
    "commit_id ++ \"\\n\"",
    ..vcs.jj_flags
  ]
}

fn jj_bookmarks() -> List(String) {
  let command = vcs.jj_bookmarks()
  [command.program, ..command.args]
}

type JjFacts {
  JjFacts(change: Option(String), bookmark: Option(String), base: String)
}

/// `@`'s change, its bookmark and the base's commit id: `@-` or the fork.
fn jj_facts(batch: Run, base: Base) -> Result(JjFacts, Failure) {
  let commands = case base {
    Uncommitted -> [jj_at(), jj_bookmarks()]
    Upstream -> [jj_at(), jj_bookmarks(), jj_fork()]
  }
  use #(outputs, _) <- result.try(batch(commands, []))
  case outputs {
    [at, bookmarks, ..fork] -> {
      use at <- result.try(succeeded(at, "jj log"))
      let #(change, parents) = case string.split(string.trim(at), "\t") {
        [change, parents] -> #(Some(change), string.split(parents, ","))
        _ -> #(None, [])
      }
      let bookmark =
        stdout_text(bookmarks)
        |> result.map(vcs.bookmark)
        |> result.unwrap(None)
        |> option.map(fn(bookmark) { bookmark.name })
      use base <- result.map(case fork {
        [] ->
          list.first(parents)
          |> result.replace_error(CommandFailed("@ has no parent"))
        [fork, ..] -> succeeded(fork, "jj log") |> result.map(string.trim)
      })
      JjFacts(change, bookmark, base)
    }
    _ -> Error(CommandFailed("jj log did not run"))
  }
}

fn jj_label(base: Base) -> String {
  case base {
    Uncommitted -> "@-"
    Upstream -> "trunk()"
  }
}

/// jj's root commit, all zeros, is no git object.
fn root_commit(commit: String) -> Bool {
  string.replace(commit, "0", "") == ""
}

fn colocated_changes(
  runner: Runner,
  batch: Run,
  root: String,
  base: Base,
) -> Result(Changes, Failure) {
  use facts <- result.try(jj_facts(batch, base))
  use #(outputs, _) <- result.try(batch([list.append(git, status_args)], []))
  use status <- result.try(case outputs {
    [first] -> succeeded(first, "git status") |> result.map(parse_status)
    _ -> Error(CommandFailed("git status did not run"))
  })
  let #(against, commit) = case root_commit(facts.base) {
    True -> #(empty_tree, None)
    False -> #(facts.base, Some(scalars.take(facts.base, 12)))
  }
  // jj tracks every file it is not told to ignore, so a file git does not
  // know yet is one jj has not snapshotted: new in `@`.
  use files <- result.try(diff_against(batch, against, status.untracked, Added))
  Ok(Changes(
    kind: "jj",
    root: runner.show(root),
    head: facts.change,
    branch: facts.bookmark,
    base:,
    label: jj_label(base),
    commit:,
    files: files.0,
    truncated: files.1,
  ))
}

fn jj_changes(
  runner: Runner,
  batch: Run,
  root: String,
  base: Base,
) -> Result(Changes, Failure) {
  use facts <- result.try(jj_facts(batch, base))
  let range = case base {
    Uncommitted -> ["-r", "@"]
    Upstream -> ["--from", fork, "--to", "@"]
  }
  use #(outputs, _) <- result.try(
    batch([list.flatten([["jj", "diff", "--git"], range, vcs.jj_flags])], []),
  )
  use patch <- result.try(case outputs {
    [patch] -> ran(patch, "jj diff")
    _ -> Error(CommandFailed("jj diff did not run"))
  })
  use _ <- result.try(exited(patch, "jj diff"))
  let sections = sections(patch.stdout)
  let count = list.length(sections)
  let all =
    list.index_map(sections, fn(section, index) {
      let #(status, old_path, path) =
        bit_array.to_string(section.header)
        |> result.map(jj_header)
        |> result.unwrap(#(Modified, None, ""))
      let #(diff, binary) = case patch.truncated && index == count - 1 {
        True -> #(Error(OverBudget), section.binary)
        False -> shown(section.text, section.binary)
      }
      let #(added, removed) = case binary {
        True -> #(0, 0)
        False -> #(section.added, section.removed)
      }
      FileChange(path, old_path, status, added, removed, binary, diff)
    })
    |> list.sort(by_path)
  let commit = case root_commit(facts.base) {
    True -> None
    False -> Some(scalars.take(facts.base, 12))
  }
  Ok(Changes(
    kind: "jj",
    root: runner.show(root),
    head: facts.change,
    branch: facts.bookmark,
    base:,
    label: jj_label(base),
    commit:,
    files: list.take(all, max_files),
    truncated: patch.truncated || list.length(all) > max_files,
  ))
}

/// A section header's status, the path a rename came from, and the path.
fn jj_header(header: String) -> #(Status, Option(String), String) {
  let lines = string.split(header, "\n")
  let after = fn(prefix) {
    list.find_map(lines, fn(line) {
      case string.starts_with(line, prefix) {
        True -> Ok(scalars.drop(line, scalars.length(prefix)))
        False -> Error(Nil)
      }
    })
  }
  let has = fn(prefix) { result.is_ok(after(prefix)) }
  case after("rename from "), after("rename to ") {
    Ok(old), Ok(new) -> #(Renamed, Some(old), new)
    _, _ -> {
      let path =
        after("+++ b/")
        |> result.lazy_or(fn() { after("--- a/") })
        |> result.lazy_or(fn() {
          after("diff --git a/") |> result.map(unpair_git_header)
        })
        |> result.unwrap("")
      let status = case has("new file mode"), has("deleted file mode") {
        True, _ -> Added
        _, True -> Deleted
        _, _ -> Modified
      }
      #(status, None, path)
    }
  }
}

/// `P b/P`: the same path twice.
fn unpair_git_header(both: String) -> String {
  scalars.take(both, { scalars.length(both) - 3 } / 2)
}

// running -----------------------------------------------------------------

fn ran(output: Result(Ran, RunError), what: String) -> Result(Ran, Failure) {
  case output {
    Ok(ran) -> Ok(ran)
    Error(Late) -> Error(TimedOut(what <> ": " <> deadline_failure()))
    Error(Missing) -> Error(CommandFailed(what <> ": not installed"))
  }
}

fn exited(ran: Ran, what: String) -> Result(Nil, Failure) {
  case ran.status {
    0 -> Ok(Nil)
    status -> Error(CommandFailed(what <> " exited " <> int.to_string(status)))
  }
}

/// The stdout of a command that exited 0, as text.
fn succeeded(
  output: Result(Ran, RunError),
  what: String,
) -> Result(String, Failure) {
  use ran <- result.try(ran(output, what))
  use _ <- result.try(exited(ran, what))
  bit_array.to_string(ran.stdout)
  |> result.replace_error(CommandFailed(
    what <> " printed paths that are not UTF-8",
  ))
}

fn stdout_text(output: Result(Ran, RunError)) -> Result(String, Nil) {
  case output {
    Ok(Ran(0, stdout, False)) -> bit_array.to_string(stdout)
    _ -> Error(Nil)
  }
}

fn first_line(bytes: BitArray) -> BitArray {
  case binary_split(bytes, <<"\n">>, []) {
    [line, ..] -> line
    [] -> bytes
  }
}

fn runner(workspace: location.Location) -> Result(#(Runner, String), Failure) {
  case workspace {
    location.Local(path) -> {
      let dir = folders.local_path(path)
      use <- bool.guard(
        !albedo_file.is_directory(dir),
        Error(Unavailable(missing(dir))),
      )
      let shell = vcs.local()
      Ok(#(
        Runner(
          find: fn(dir) {
            Ok(
              vcs.find(shell, dir)
              |> option.map(fn(checkout) {
                #(checkout, shell.exists(checkout.root <> "/.git"))
              }),
            )
          },
          batch: local_batch,
          show: fn(path) { path },
        ),
        dir,
      ))
    }
    location.Remote(user, name, dir) -> {
      use target <- result.try(
        location.ssh_target(workspace)
        |> result.replace_error(Unavailable(failure(400, "not a host"))),
      )
      use host <- result.try(
        ssh.ready(target, ssh.boot_wait_ms)
        |> result.map_error(fn(why) {
          Unavailable(folders.unreachable(target, why))
        }),
      )
      let show = fn(path) {
        location.to_string(location.Remote(user, name, path))
      }
      Ok(#(
        Runner(
          find: remote_find(host, target, show, _),
          batch: fn(root, commands, reads, timeout_ms) {
            remote_batch(host, target, root, commands, reads, timeout_ms)
          },
          show:,
        ),
        dir,
      ))
    }
  }
}

fn missing(dir: String) -> folders.Failure {
  failure(404, dir <> " is not a directory")
}

fn failure(status: Int, message: String) -> folders.Failure {
  #(status, json.object([#("error", json.string(message))]))
}

fn local_batch(
  root: String,
  commands: List(List(String)),
  reads: List(String),
  timeout_ms: Int,
) -> Result(Batch, Failure) {
  let outputs = run_all(commands, root, timeout_ms, stdout_cap)
  Ok(#(outputs, read_heads(root, reads, #(file_limit, head_budget))))
}

/// The gather's answer to `remote_batch` and `remote_find`, past the ssh
/// round trip itself.
const gather_slack_ms = 5000

fn remote_find(
  host: ssh.Host,
  target: String,
  show: fn(String) -> String,
  dir: String,
) -> Result(Option(#(vcs.Checkout, Bool)), Failure) {
  let request =
    json.object([
      #("route", json.string("repo")),
      #("dir", json.string(dir)),
      #("plans", json.object([])),
    ])
  // Finding the checkout is a step of this answer, so it gets the answer's
  // deadline rather than the folder picker's quick existence probe.
  use answer <- result.try(gather(host, request, deadline_ms + gather_slack_ms))
  let decoder = {
    use directory <- decode.field("directory", decode.bool)
    use exists <- decode.optional_field(
      "exists",
      [],
      decode.list(decode.string),
    )
    decode.success(#(directory, exists))
  }
  use #(directory, exists) <- result.try(
    json.parse(answer, decoder) |> result.replace_error(badly(target)),
  )
  use <- bool.guard(!directory, Error(Unavailable(missing(show(dir)))))
  let exists = fn(path) { list.contains(exists, path) }
  let shell = vcs.Shell(exists:, run: fn(_, _) { Error(Nil) })
  Ok(
    vcs.find(shell, dir)
    |> option.map(fn(checkout) { #(checkout, exists(checkout.root <> "/.git")) }),
  )
}

fn remote_batch(
  host: ssh.Host,
  target: String,
  root: String,
  commands: List(List(String)),
  reads: List(String),
  timeout_ms: Int,
) -> Result(Batch, Failure) {
  let request =
    json.object([
      #("route", json.string("run")),
      #("root", json.string(root)),
      #("commands", json.array(commands, json.array(_, json.string))),
      #("reads", json.array(reads, json.string)),
      #("cap", json.int(stdout_cap)),
      #("head_limit", json.int(file_limit)),
      #("head_budget", json.int(head_budget)),
      #("deadline", json.float(int.to_float(timeout_ms) /. 1000.0)),
    ])
  use answer <- result.try(gather(host, request, timeout_ms + gather_slack_ms))
  let base64 =
    decode.then(decode.string, fn(data) {
      case bit_array.base64_decode(data) {
        Ok(bytes) -> decode.success(bytes)
        Error(Nil) -> decode.failure(<<>>, "base64")
      }
    })
  let output =
    decode.one_of(
      decode.field("timed_out", decode.bool, fn(_) {
        decode.success(Error(Late))
      }),
      [
        decode.field("missing", decode.bool, fn(_) {
          decode.success(Error(Missing))
        }),
        {
          use status <- decode.field("status", decode.int)
          use stdout <- decode.field("stdout", base64)
          use truncated <- decode.field("truncated", decode.bool)
          decode.success(Ok(Ran(status, stdout, truncated)))
        },
      ],
    )
  let head =
    decode.optional({
      use size <- decode.field("size", decode.int)
      use lines <- decode.field("lines", decode.int)
      use bytes <- decode.field("data", base64)
      decode.success(Head(size, lines, bytes))
    })
    |> decode.map(option.to_result(_, Nil))
  let decoder = {
    use outputs <- decode.field("outputs", decode.list(output))
    use heads <- decode.field("heads", decode.list(head))
    decode.success(#(outputs, heads))
  }
  json.parse(answer, decoder) |> result.replace_error(badly(target))
}

fn gather(
  host: ssh.Host,
  request: json.Json,
  timeout_ms: Int,
) -> Result(String, Failure) {
  ssh.gather(host, request, timeout_ms)
  |> result.map_error(fn(why) { Unavailable(failure(502, why)) })
}

fn badly(target: String) -> Failure {
  Unavailable(failure(502, "the gather on " <> target <> " answered badly"))
}

/// A git-format patch's per-file sections.
pub type Section {
  Section(
    header: BitArray,
    text: BitArray,
    added: Int,
    removed: Int,
    binary: Bool,
  )
}

/// A git-format patch as its per-file sections: each file's text from its
/// `diff --git` line, its header lines (up to the first hunk or binary
/// marker), the lines it adds and removes, and whether it is binary. A
/// section cut short by a stdout cap is the last one.
fn sections(patch: BitArray) -> List(Section) {
  let first = case patch {
    <<"diff --git ":utf8, _:bytes>> -> [0]
    _ -> []
  }
  let later =
    binary_matches(patch, <<"\ndiff --git ">>)
    |> list.map(fn(match) { match.0 + 1 })
  let starts = list.append(first, later)
  let ends = list.drop(starts, 1) |> list.append([bit_array.byte_size(patch)])
  list.zip(starts, ends)
  |> list.filter_map(fn(range) {
    bit_array.slice(patch, range.0, range.1 - range.0) |> result.map(section)
  })
}

fn section(text: BitArray) -> Section {
  let lines = binary_split(text, <<"\n">>, [Global])
  let #(header, body) = list.split_while(lines, fn(line) { !body_start(line) })
  let counted = list.filter(body, fn(line) { !binary_marker(line) })
  let added = list.count(counted, fn(line) { prefixed(line, 0x2B) })
  let removed = list.count(counted, fn(line) { prefixed(line, 0x2D) })
  Section(
    header: bit_array.concat(list.intersperse(header, <<"\n">>)),
    text: text,
    added: added,
    removed: removed,
    binary: list.any(body, binary_marker),
  )
}

fn prefixed(line: BitArray, byte: Int) -> Bool {
  case line {
    <<first, _:bytes>> -> first == byte
    _ -> False
  }
}

fn body_start(line: BitArray) -> Bool {
  case line {
    <<"@@ ":utf8, _:bytes>> -> True
    _ -> binary_marker(line)
  }
}

fn binary_marker(line: BitArray) -> Bool {
  case line {
    <<"Binary files ":utf8, _:bytes>> -> True
    <<"GIT binary patch":utf8, _:bytes>> -> True
    _ -> False
  }
}

/// The `global` option of `binary:split`.
type SplitOption {
  Global
}

@external(erlang, "binary", "split")
fn binary_split(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)

@external(erlang, "binary", "matches")
fn binary_matches(bytes: BitArray, pattern: BitArray) -> List(#(Int, Int))

/// Each command (an argv) run at `cwd` side by side, answered in order.
fn run_all(
  commands: List(List(String)),
  cwd: String,
  timeout_ms: Int,
  cap: Int,
) -> List(Result(Ran, RunError)) {
  commands
  |> list.map(fn(command) {
    let answer = process.new_subject()
    process.spawn(fn() {
      let outcome = case command {
        [program, ..arguments] -> run(program, arguments, cwd, timeout_ms, cap)
        [] -> Error(Missing)
      }
      process.send(answer, outcome)
    })
    answer
  })
  |> list.map(process.receive_forever)
}

/// One command, through its port: `Late` when it outlives `timeout_ms`, and
/// its stdout kept up to `cap` bytes. Stderr is dropped: a missing upstream
/// candidate fails on every poll, and the daemon log is no place for that.
fn run(
  program: String,
  arguments: List(String),
  cwd: String,
  timeout_ms: Int,
  cap: Int,
) -> Result(Ran, RunError) {
  case
    albedo_ports.find_executable(program),
    albedo_ports.find_executable("sh")
  {
    Ok(executable), Ok(sh) -> {
      let quiet = ["-c", "exec \"$0\" \"$@\" 2>/dev/null", executable]
      case
        albedo_ports.start(sh, [
          albedo_ports.Args(list.append(quiet, arguments)),
          albedo_ports.Cd(cwd),
          albedo_ports.ExitStatus,
          albedo_ports.Binary,
          albedo_ports.Hide,
          albedo_ports.Env(subprocess.command_environment()),
        ])
      {
        Ok(port) ->
          drain(port, [], 0, cap, albedo_clock.monotonic_ms() + timeout_ms)
        Error(_) -> Error(Missing)
      }
    }
    _, _ -> Error(Missing)
  }
}

/// Reads stdout until the program exits, keeping chunks while under `cap`
/// and counting every byte, so `truncated` is exact.
fn drain(
  port: Port,
  kept: List(BitArray),
  size: Int,
  cap: Int,
  deadline: Int,
) -> Result(Ran, RunError) {
  case albedo_ports.next(port, albedo_ports.remaining(deadline)) {
    Ok(albedo_ports.Data(data)) -> {
      let kept = case size >= cap {
        True -> kept
        False -> [data, ..kept]
      }
      drain(port, kept, size + bit_array.byte_size(data), cap, deadline)
    }
    Ok(albedo_ports.Exited(status)) -> {
      let bytes = bit_array.concat(list.reverse(kept))
      let length = int.min(cap, bit_array.byte_size(bytes))
      let stdout = bit_array.slice(bytes, 0, length) |> result.unwrap(bytes)
      Ok(Ran(status, stdout, size > cap))
    }
    Ok(_) -> drain(port, kept, size, cap, deadline)
    Error(Nil) -> {
      albedo_ports.kill(port)
      Error(Late)
    }
  }
}

/// Lines are counted only in files up to this many bytes.
const counted_bytes = 67_108_864

/// A file read only for its head gives this many bytes, enough to tell
/// binary content.
const sniff_bytes = 8000

/// The head of each path under `root`: its size, line count and first bytes.
/// A file within the head limit is read whole while the heads read so far
/// stay within the budget. Any other file gives its first `sniff_bytes`.
fn read_heads(
  root: String,
  paths: List(String),
  limits: #(Int, Int),
) -> List(Result(Head, Nil)) {
  let #(head_limit, budget) = limits
  list.map_fold(paths, budget, fn(left, path) {
    read_head(disk.join(root, path), head_limit, left)
  }).1
}

fn read_head(
  path: String,
  head_limit: Int,
  left: Int,
) -> #(Int, Result(Head, Nil)) {
  case disk.info(path) {
    Ok(disk.Info(disk.Regular, size, _)) -> {
      let whole = size <= head_limit && size <= left
      let want = case whole {
        True -> size
        False -> int.min(size, sniff_bytes)
      }
      let spent = case whole {
        True -> size
        False -> 0
      }
      case read_lines(path, size, want) {
        Ok(#(lines, bytes)) -> #(left - spent, Ok(Head(size, lines, bytes)))
        Error(Nil) -> #(left, Error(Nil))
      }
    }
    _ -> #(left, Error(Nil))
  }
}

fn read_lines(
  path: String,
  size: Int,
  want: Int,
) -> Result(#(Int, BitArray), Nil) {
  use read <- albedo_file.with_reader(path, read_ahead: 65_536, open_error: Nil)
  case size <= counted_bytes {
    True -> count_lines(read, want, 0, <<>>, <<>>)
    False -> read_prefix(read, want)
  }
}

fn read_prefix(
  read: albedo_file.Reader,
  want: Int,
) -> Result(#(Int, BitArray), Nil) {
  case read(int.max(want, 1)) {
    Ok(bytes) -> {
      let keep = int.min(want, bit_array.byte_size(bytes))
      let kept = bit_array.slice(bytes, 0, keep) |> result.unwrap(bytes)
      Ok(#(0, kept))
    }
    Error(Nil) -> Error(Nil)
  }
}

/// Newlines, plus one for a last line without one.
fn count_lines(
  read: albedo_file.Reader,
  want: Int,
  count: Int,
  kept: BitArray,
  last: BitArray,
) -> Result(#(Int, BitArray), Nil) {
  case read(1_048_576) {
    Ok(<<>>) ->
      case last {
        <<>> | <<"\n">> -> Ok(#(count, kept))
        _ -> Ok(#(count + 1, kept))
      }
    Ok(chunk) -> {
      let size = bit_array.byte_size(chunk)
      let have = bit_array.byte_size(kept)
      let kept = case have < want {
        True -> {
          let more =
            bit_array.slice(chunk, 0, int.min(want - have, size))
            |> result.unwrap(<<>>)
          bit_array.append(kept, more)
        }
        False -> kept
      }
      let newlines = list.length(binary_matches(chunk, <<"\n">>))
      let last = bit_array.slice(chunk, size - 1, 1) |> result.unwrap(last)
      count_lines(read, want, count + newlines, kept, last)
    }
    Error(Nil) -> Error(Nil)
  }
}

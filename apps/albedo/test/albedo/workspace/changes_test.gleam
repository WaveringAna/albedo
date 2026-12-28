//// A checkout's changes (`changes.read`) and the folder listing with files
//// come from the real git and jj, so a stub would not catch a misread of
//// what they print: a wrong status for a kind of change, a lost rename
//// source, a binary or oversized diff shown, a count or byte limit
//// skipped, a diff kept past the budget, a wrong base for the upstream
//// fork point, or a read that writes git's index or a jj operation. These
//// run git and jj in scratch repositories and call the owners directly;
//// the HTTP adapter over the values is a thin projection. The budget's
//// order rule is pure, so it is a property over `changes.spend`. The jj
//// cases skip when jj is not installed.

import albedo/support/scratch
import albedo/workspace/changes.{
  type FileChange, Added, Binary, Deleted, FileChange, Modified, OverBudget,
  Renamed, TooLarge, Uncommitted, Untracked, Upstream,
}
import albedo/workspace/folders
import albedo/workspace/local_run
import albedo_file
import albedo_property
import albedo_sdk/location
import albedo_sdk/worktree as contract
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import qcheck

fn run(program: String, args: List(String), cwd: String) -> String {
  let assert Ok(output) =
    contract.exec(local_run.run, program, args, cwd, 30_000)
  output
}

fn git(args: List(String), cwd: String) -> String {
  run("git", ["-c", "user.name=t", "-c", "user.email=t@t", ..args], cwd)
}

fn jj(args: List(String), cwd: String) -> String {
  run("jj", list.append(args, ["--no-pager", "--color=never"]), cwd)
}

fn jj_installed() -> Bool {
  case contract.exec(local_run.run, "jj", ["--version"], "/", 30_000) {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn write(dir: String, relative: String, text: String) -> Nil {
  let _ = scratch.write(dir, relative, text)
  Nil
}

fn remove(path: String) -> Nil {
  let _ = delete_file(path)
  Nil
}

fn read_bytes(path: String) -> BitArray {
  let assert Ok(bytes) = albedo_file.read(path)
  bytes
}

fn indices(count: Int) -> List(Int) {
  case count {
    0 -> []
    _ -> list.append(indices(count - 1), [count - 1])
  }
}

/// `count` lines of 100 bytes each.
fn lines(count: Int) -> String {
  indices(count)
  |> list.map(fn(index) { string.pad_start(int.to_string(index), 99, "0") })
  |> list.map(fn(line) { line <> "\n" })
  |> string.concat
}

fn read(dir: String, base: changes.Base) -> changes.Changes {
  let assert Ok(found) = changes.read(location.Local(dir), base)
  found
}

fn statuses(found: changes.Changes) -> List(#(String, changes.Status)) {
  list.map(found.files, fn(file) { #(file.path, file.status) })
}

/// A clone of a bare remote, one local commit ahead of origin/main, with
/// every kind of change, staged and not, and two ignored paths.
fn git_project(root: String) -> String {
  let remote = root <> "/remote.git"
  let repo = root <> "/project"
  git(["init", "-q", "--bare", "-b", "main", remote], root)
  git(["clone", "-q", remote, repo], root)
  git(["symbolic-ref", "HEAD", "refs/heads/main"], repo)
  write(repo, "mod.txt", "a\nb\nc\n")
  write(repo, "del.txt", "gone\n")
  write(repo, "ren.txt", lines(20))
  scratch.write_bytes(repo <> "/bin.dat", repeat(<<0, 1, 2>>, 10))
  write(repo, "big.txt", "small\n")
  write(repo, ".gitignore", "build/\n*.log\nlinked\n")
  git(["add", "."], repo)
  git(["commit", "-q", "-m", "one"], repo)
  git(["push", "-q", "-u", "origin", "main"], repo)
  write(repo, "committed.txt", "local\n")
  git(["add", "committed.txt"], repo)
  git(["commit", "-q", "-m", "two"], repo)
  write(repo, "mod.txt", "a\nB\nc\nd\n")
  remove(repo <> "/del.txt")
  git(["mv", "ren.txt", "renamed.txt"], repo)
  write(repo, "staged.txt", "new\n")
  git(["add", "staged.txt"], repo)
  scratch.write_bytes(repo <> "/bin.dat", repeat(<<0, 3, 2>>, 10))
  write(repo, "big.txt", lines(3000))
  write(repo, "new.txt", "u1\nu2")
  scratch.write_bytes(repo <> "/blob.bin", repeat(<<0>>, 100))
  write(repo, "build/out.o", "ignored\n")
  write(repo, "run.log", "ignored\n")
  repo
}

fn repeat(bytes: BitArray, times: Int) -> BitArray {
  list.repeat(bytes, times)
  |> list.fold(<<>>, fn(all, more) { <<all:bits, more:bits>> })
}

pub fn a_git_checkout_reports_every_change_against_head_and_upstream_test() -> Nil {
  let root = scratch.directory("albedo-changes-")
  let repo = git_project(root)
  let index = read_bytes(repo <> "/.git/index")
  let head = string.trim(git(["rev-parse", "--short=7", "HEAD"], repo))
  let pushed = string.trim(git(["rev-parse", "--short=7", "origin/main"], repo))

  let found = read(repo, Uncommitted)
  assert #(found.kind, found.root, found.head, found.branch)
    == #(changes.Git, repo, Some(head), Some("main"))
  assert #(found.base, found.label, found.commit)
    == #(Uncommitted, "HEAD", Some(head))
  assert !found.truncated
  assert statuses(found)
    == [
      #("big.txt", Modified),
      #("bin.dat", Modified),
      #("blob.bin", Untracked),
      #("del.txt", Deleted),
      #("mod.txt", Modified),
      #("new.txt", Untracked),
      #("renamed.txt", Renamed),
      #("staged.txt", Added),
    ]
  let files =
    dict.from_list(list.map(found.files, fn(file) { #(file.path, file) }))
  let file = fn(path) {
    let assert Ok(file) = dict.get(files, path)
    file
  }
  let assert FileChange(
    added: 2,
    removed: 1,
    binary: False,
    old_path: None,
    diff: Ok(diff),
    ..,
  ) = file("mod.txt")
  assert string.starts_with(diff, "diff --git a/mod.txt b/mod.txt\n")
  assert string.contains(diff, "--- a/mod.txt\n+++ b/mod.txt\n")
  assert string.contains(diff, "\n-b\n+B\n")
  assert file("renamed.txt").old_path == Some("ren.txt")
  assert file("del.txt").removed == 1
  assert file("staged.txt").added == 1
  list.each(["bin.dat", "blob.bin"], fn(path) {
    let FileChange(binary:, diff:, added:, removed:, ..) = file(path)
    assert #(path, binary, diff, added, removed)
      == #(path, True, Error(Binary), 0, 0)
  })
  let FileChange(diff:, added:, removed:, ..) = file("big.txt")
  assert #(diff, added, removed) == #(Error(TooLarge), 3000, 1)
  let FileChange(diff:, added:, removed:, ..) = file("new.txt")
  assert #(added, removed) == #(2, 0)
  assert diff
    == Ok(
      "diff --git a/new.txt b/new.txt\nnew file mode 100644\n--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1,2 @@\n+u1\n+u2\n\\ No newline at end of file",
    )

  let upstream = read(repo, Upstream)
  assert #(upstream.base, upstream.label, upstream.commit)
    == #(Upstream, "origin/main", Some(pushed))
  let listed = statuses(upstream)
  assert list.key_find(listed, "committed.txt") == Ok(Added)
  assert list.key_find(listed, "new.txt") == Ok(Untracked)
  assert list.key_find(statuses(found), "committed.txt") == Error(Nil)

  // Three 200 KB diffs fit the budget, the fourth does not, and every diff
  // after the first one left out is left out too.
  list.each(["a", "b", "c", "d", "e"], fn(name) {
    write(repo, "page-" <> name <> ".txt", lines(2000))
  })
  let paged = read(repo, Uncommitted)
  let pages =
    list.filter(paged.files, fn(file) { string.starts_with(file.path, "page-") })
  assert list.map(pages, fn(file) { #(file.path, file.added, omitted(file)) })
    == [
      #("page-a.txt", 2000, None),
      #("page-b.txt", 2000, None),
      #("page-c.txt", 2000, None),
      #("page-d.txt", 2000, Some(OverBudget)),
      #("page-e.txt", 2000, Some(OverBudget)),
    ]
  assert list.filter(paged.files, fn(file) {
      string.compare(file.path, "page-d.txt") == order.Gt
      && omitted(file) == None
    })
    == []

  // Reading never wrote the index.
  assert read_bytes(repo <> "/.git/index") == index
  scratch.cleanup(root)
}

fn omitted(file: FileChange) -> option.Option(changes.Omitted) {
  case file.diff {
    Ok(_) -> None
    Error(why) -> Some(why)
  }
}

pub fn untracked_files_are_capped_by_count_and_by_patch_size_test() -> Nil {
  let root = scratch.directory("albedo-changes-")
  let many = root <> "/many"
  git(["init", "-q", "-b", "main", many], root)
  let names =
    list.map(indices(1001), fn(index) {
      "file-" <> string.pad_start(int.to_string(index), 4, "0") <> ".txt"
    })
  list.each(names, fn(name) { write(many, name, "") })
  let found = read(many, Uncommitted)
  assert list.map(found.files, fn(file) { file.path }) == list.take(names, 1000)
  assert found.truncated

  // 2600 lines are 260 000 bytes, under the file limit, but the patch's
  // `+` on each line carries the diff past it. An unborn HEAD compares
  // with nothing.
  let fresh = root <> "/fresh"
  git(["init", "-q", "-b", "main", fresh], root)
  write(fresh, "draft.md", "# draft\n")
  write(fresh, "new.txt", lines(2600))
  let found = read(fresh, Uncommitted)
  assert #(found.head, found.base, found.label, found.commit)
    == #(None, Uncommitted, "HEAD", None)
  assert list.map(found.files, fn(file) {
      #(file.path, file.status, file.added, file.removed, omitted(file))
    })
    == [
      #("draft.md", Untracked, 1, 0, None),
      #("new.txt", Untracked, 2600, 0, Some(TooLarge)),
    ]
  scratch.cleanup(root)
}

pub fn a_folder_outside_a_checkout_or_without_upstream_is_refused_test() -> Nil {
  let root = scratch.directory("albedo-changes-")
  let plain = root <> "/plain"
  write(plain, "notes.txt", "x\n")
  let assert Error(changes.NotARepository(_)) =
    changes.read(location.Local(plain), Uncommitted)
  let lone = root <> "/lone"
  git(["init", "-q", "-b", "main", lone], root)
  write(lone, "a.txt", "a\n")
  git(["add", "."], lone)
  git(["commit", "-q", "-m", "one"], lone)
  let assert Error(changes.NoUpstream(_)) =
    changes.read(location.Local(lone), Upstream)
  scratch.cleanup(root)
}

pub fn jj_changes_are_read_without_writing_an_operation_test() -> Nil {
  case jj_installed() {
    False -> Nil
    True -> {
      let root = scratch.directory("albedo-changes-")
      colocated_jj(root <> "/colocated")
      jj_alone(root <> "/alone")
      scratch.cleanup(root)
    }
  }
}

fn operations(repo: String) -> String {
  jj(
    ["op", "log", "--no-graph", "--ignore-working-copy", "-T", "id ++ \"\\n\""],
    repo,
  )
}

fn colocated_jj(repo: String) -> Nil {
  write(repo, "a.txt", "one\n")
  write(repo, "b.txt", "bee\n")
  jj(["git", "init", "--colocate"], repo)
  jj(["commit", "-m", "one"], repo)
  jj(["bookmark", "create", "main", "-r", "@-"], repo)
  write(repo, "a.txt", "two\n")
  remove(repo <> "/b.txt")
  jj(["status"], repo)
  let parent =
    string.trim(jj(
      ["log", "-r", "@-", "--no-graph", "-T", "commit_id.short(12)"],
      repo,
    ))
  // Not snapshotted yet: git sees it, so the colocated answer does.
  write(repo, "later.txt", "later\n")
  let before = operations(repo)

  let found = read(repo, Uncommitted)
  assert #(found.kind, found.branch) == #(changes.Jj, Some("main"))
  assert #(found.base, found.label, found.commit)
    == #(Uncommitted, "@-", Some(parent))
  assert statuses(found)
    == [#("a.txt", Modified), #("b.txt", Deleted), #("later.txt", Added)]
  // Without a remote, trunk() is the root: everything is new.
  let upstream = read(repo, Upstream)
  assert #(upstream.base, upstream.label, upstream.commit)
    == #(Upstream, "trunk()", None)
  assert statuses(upstream) == [#("a.txt", Added), #("later.txt", Added)]
  assert operations(repo) == before
}

fn jj_alone(repo: String) -> Nil {
  write(repo, "a.txt", "one\n")
  jj(["git", "init", "--no-colocate"], repo)
  jj(["commit", "-m", "one"], repo)
  write(repo, "a.txt", "two\n")
  write(repo, "c.txt", "sea\n")
  jj(["status"], repo)
  write(repo, "later.txt", "later\n")
  let before = operations(repo)
  // Without git, the answer is as fresh as jj's last snapshot.
  let found = read(repo, Uncommitted)
  assert list.map(found.files, fn(file) {
      #(file.path, file.status, file.added, file.removed)
    })
    == [#("a.txt", Modified, 1, 1), #("c.txt", Added, 1, 0)]
  let assert [FileChange(diff: Ok(diff), ..), _] = found.files
  assert string.contains(diff, "+two")
  assert operations(repo) == before
}

pub fn a_listing_with_files_marks_what_git_ignores_test() -> Nil {
  let root = scratch.directory("albedo-changes-")
  let repo = git_project(root)
  let _ = make_symlink(repo <> "/build", repo <> "/linked")
  let assert Ok(plain) = folders.directory(repo, False)
  assert list.map(plain.items, fn(item) { item.name })
    == [".git", "build", "linked"]

  let assert Ok(listed) = folders.directory(repo, True)
  assert list.map(listed.items, fn(item) {
      #(item.name, item.file, item.ignored)
    })
    == [
      #(".git", False, Some(False)),
      #("build", False, Some(True)),
      #("linked", False, Some(True)),
      #(".gitignore", True, Some(False)),
      #("big.txt", True, Some(False)),
      #("bin.dat", True, Some(False)),
      #("blob.bin", True, Some(False)),
      #("committed.txt", True, Some(False)),
      #("mod.txt", True, Some(False)),
      #("new.txt", True, Some(False)),
      #("renamed.txt", True, Some(False)),
      #("run.log", True, Some(True)),
      #("staged.txt", True, Some(False)),
    ]
  let assert Ok(mod) =
    list.find(listed.items, fn(item) { item.name == "mod.txt" })
  assert #(mod.size, mod.location) == #(8, repo <> "/mod.txt")
  let assert Ok(ignore) =
    list.find(listed.items, fn(item) { item.name == ".gitignore" })
  assert ignore.hidden

  let outside = root <> "/outside"
  write(outside, "notes.txt", "x\n")
  let assert Ok(outside) = folders.directory(outside, True)
  assert list.map(outside.items, fn(item) {
      #(item.name, item.file, item.ignored)
    })
    == [#("notes.txt", True, None)]
  scratch.cleanup(root)
}

/// Files whose diffs are text drawn from a few characters, one of which
/// JSON escapes, or left out for being binary.
fn spent_files() -> qcheck.Generator(#(List(FileChange), Int)) {
  let text =
    qcheck.generic_list(
      qcheck.from_generators(qcheck.return("a"), [
        qcheck.return("\""),
        qcheck.return("\n"),
      ]),
      qcheck.bounded_int(0, 12),
    )
    |> qcheck.map(string.concat)
  let diff =
    qcheck.from_generators(qcheck.map(text, Ok), [
      qcheck.return(Error(Binary)),
    ])
  use diffs <- qcheck.bind(qcheck.generic_list(diff, qcheck.bounded_int(0, 8)))
  use budget <- qcheck.map(qcheck.bounded_int(0, 60))
  let files =
    list.index_map(diffs, fn(diff, index) {
      FileChange("f" <> int.to_string(index), None, Modified, 1, 0, False, diff)
    })
  #(files, budget)
}

/// A diff's size as a JSON string: two quotes, and two bytes for an escaped
/// character.
fn encoded_size(text: String) -> Int {
  string.to_graphemes(text)
  |> list.fold(2, fn(size, char) {
    case char {
      "a" -> size + 1
      _ -> size + 2
    }
  })
}

pub fn spending_the_budget_leaves_out_every_diff_after_the_first_too_large_test() -> Nil {
  use #(files, budget) <- albedo_property.run(300, spent_files())
  let found =
    changes.Changes(
      kind: changes.Git,
      root: "/repo",
      head: None,
      branch: None,
      base: Uncommitted,
      label: "HEAD",
      commit: None,
      files:,
      truncated: False,
    )
  let spent = changes.spend(found, budget).files
  let pairs = list.zip(files, spent)
  // Only text diffs are left out, and nothing else about a file changes.
  assert list.all(pairs, fn(pair) {
    let #(before, after) = pair
    FileChange(..after, diff: before.diff) == before
    && { after.diff == before.diff || after.diff == Error(OverBudget) }
  })
  let texts =
    list.filter_map(pairs, fn(pair) {
      case pair.0.diff {
        Ok(text) -> Ok(#(text, pair.1.diff == Ok(text)))
        Error(_) -> Error(Nil)
      }
    })
  let #(kept, dropped) = list.split_while(texts, fn(text) { text.1 })
  let kept_size =
    list.fold(kept, 0, fn(size, text) { size + encoded_size(text.0) })
  // The diffs kept come first, fit the budget, and the first one left out
  // would not have fit; every one after it is left out too.
  assert kept_size <= budget
  case dropped {
    [] -> Nil
    [first, ..] -> {
      assert kept_size + encoded_size(first.0) > budget
      assert list.all(dropped, fn(text) { !text.1 })
    }
  }
}

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

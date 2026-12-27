//// Which saved files expiry deletes: Python state (`maintenance.reclaim`)
//// and saved pastes (`pastes.prune_tree`).
////
//// Expiry deletes files the daemon cannot recreate. The defects are deleting
//// too much (a protected session's file, a young orphan's, a kept archive) and
//// deleting too little (an expired session's file, an old orphan, an archive
//// left without its primary). The decision reads only the kernels folder, the
//// session lists it is given, and `now`, so a temporary home replaces the
//// end-to-end runs that restarted a daemon and waited for its sweep. The
//// oracle is the rule in the function's documentation: an expired session's
//// file goes unless protected; a file of no known session goes once it was
//// last written a day ago or earlier; the job book and the archive of
//// originals go with their state file, and an archive with no state file
//// goes on the same rule.

import albedo/records/attachments/pastes
import albedo/session/registry/maintenance
import albedo/support/scratch
import albedo_file/info
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/list
import qcheck.{type Generator}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "filelib", "is_regular")
fn is_regular(path: String) -> Bool

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

/// What one session id has on disk and how the sweep sees it.
type Entry {
  Entry(
    state: Bool,
    jobs: Bool,
    originals: Bool,
    expired: Bool,
    protected: Bool,
    known: Bool,
  )
}

fn entry() -> Generator(Entry) {
  let flag = qcheck.bool()
  use state, jobs, originals, expired, protected, known <- qcheck.map6(
    flag,
    flag,
    flag,
    flag,
    flag,
    flag,
  )
  Entry(state:, jobs: state && jobs, originals:, expired:, protected:, known:)
}

const ids = ["s0", "s1", "s2", "s3", "s4", "s5"]

fn case_() -> Generator(#(List(Entry), Bool)) {
  qcheck.tuple2(
    qcheck.fixed_length_list_from(entry(), list.length(ids)),
    // Whether every file was last written more than a day before `now`.
    qcheck.bool(),
  )
}

/// The documented rule for one id.
fn due(entry: Entry, old: Bool) -> Bool {
  case entry.expired {
    True -> !entry.protected
    False -> !entry.known && old
  }
}

pub fn reclaim_deletes_exactly_the_documented_files_test() -> Nil {
  use #(entries, old) <- albedo_property.run(60, case_())
  let home = scratch.directory("runtime-workspace-")
  let kernels = home <> "/kernels"
  let _ = make_dir(kernels)
  let pairs = list.zip(ids, entries)
  list.each(pairs, write_entry(kernels, _))
  let assert Ok(directory) = info.read(kernels)
  let now = case old {
    True -> directory.mtime + 2 * 86_400
    False -> directory.mtime + 60
  }
  maintenance.reclaim(
    home,
    now,
    selected_ids(pairs, fn(entry) { entry.expired }),
    selected_ids(pairs, fn(entry) { entry.protected }),
    selected_ids(pairs, fn(entry) { entry.known }),
  )
  let observed =
    list.map(ids, fn(id) {
      let path = kernels <> "/" <> id <> ".state"
      #(
        is_regular(path),
        is_regular(path <> ".jobs.json"),
        is_dir(path <> ".originals"),
      )
    })
  let expected =
    list.map(entries, fn(entry) {
      let gone = due(entry, old)
      #(entry.state && !gone, entry.jobs && !gone, entry.originals && !gone)
    })
  scratch.cleanup(home)
  assert observed == expected
}

/// Pastes older than the cutoff go, younger ones stay, and a session folder
/// left empty goes with them.
pub fn pastes_older_than_the_cutoff_are_pruned_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let root = home <> "/pastes"
  let _ = make_dir(root)
  list.each(["a", "b"], fn(session) {
    let _ = make_dir(root <> "/" <> session)
    let _ = write_file(root <> "/" <> session <> "/1.md", <<"pasted">>)
    let _ = write_file(root <> "/" <> session <> "/2.md", <<"pasted">>)
    Nil
  })
  let assert Ok(last) = info.read(root <> "/b/2.md")
  let now = last.mtime
  assert pastes.prune_tree(root, now - 60) == 0
  assert is_regular(root <> "/a/1.md")
  assert pastes.prune_tree(root, now + 60) == 4
  assert !is_dir(root <> "/a") && !is_dir(root <> "/b")
  scratch.cleanup(home)
}

fn write_entry(kernels: String, pair: #(String, Entry)) -> Nil {
  let #(id, entry) = pair
  let path = kernels <> "/" <> id <> ".state"
  case entry.state {
    True -> {
      let _ = write_file(path, <<"state">>)
      Nil
    }
    False -> Nil
  }
  case entry.jobs {
    True -> {
      let _ = write_file(path <> ".jobs.json", <<"[]">>)
      Nil
    }
    False -> Nil
  }
  case entry.originals {
    True -> {
      let _ = make_dir(path <> ".originals")
      let _ = write_file(path <> ".originals/original.state", <<"o">>)
      Nil
    }
    False -> Nil
  }
}

fn selected_ids(
  pairs: List(#(String, Entry)),
  keep: fn(Entry) -> Bool,
) -> List(String) {
  list.filter_map(pairs, fn(pair) {
    case keep(pair.1) {
      True -> Ok(pair.0)
      False -> Error(Nil)
    }
  })
}

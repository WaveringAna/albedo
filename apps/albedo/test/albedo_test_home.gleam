//// Native tests discover settings under ALBEDO_HOME and instructions and skills
//// under HOME. Both roots belong to this run so developer files cannot change
//// the tests' compositions or discovery work.
////
//// The directory is the run's scratch space: <root>/gleam-<pid> under the root
//// the Python suites share (test/scratch.py). It is also TMPDIR, so every file a
//// test writes is removed with it when the run ends, and a run that died first
//// is swept by the next Python suite, which removes the <name>-<pid> directories
//// of processes that no longer exist. Kernels keep their run directories under
//// it too, and leave when it disappears.
////
//// Every module in the run reads this one home, so none may save settings in
//// it: a composition preparation keys its session's saved settings and
//// refuses when they change under it (robot-docs/testing.md, "The shared home
//// in `gleam test`"). A module that saves settings gives itself a private home.
//// `cleanup` reports the saved settings and global discovery files a module
//// left in the shared roots, and the run fails on them.

import albedo_env
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Settings documents a save writes, and the record of an interrupted one.
const saved = [
  "config.json", "extensions.json", "capabilities.json", "creds.json",
  "settings-revisions.json", ".settings-recovery", "hooks.json",
]

/// The user home's global instruction and skill roots.
const discovered = [".albedo", ".agents", "AGENTS.md", "CLAUDE.md"]

pub fn isolate() -> Nil {
  let root = case albedo_env.lookup("ALBEDO_TEST_TMP") {
    Some(root) -> root
    None -> "/tmp/albedo-tests"
  }
  let dir = root <> "/gleam-" <> charlist.to_string(getpid())
  let user_home = dir <> "/user-home"
  assert ensure_path(root) == atom.to_dynamic(atom.create("ok"))
  assert make_dir(dir) == atom.to_dynamic(atom.create("ok"))
  assert make_dir(user_home) == atom.to_dynamic(atom.create("ok"))
  let _ = put(key(), dir)
  albedo_env.set("ALBEDO_HOME", dir)
  albedo_env.set("TMPDIR", dir)
  albedo_env.set("HOME", user_home)
  assert albedo_env.get("HOME") == user_home
  assert albedo_env.get("ALBEDO_HOME") == dir
  // A detached kernel a test never stopped ends soon after, not in an hour.
  albedo_env.set("ALBEDO_KERNEL_GRACE_SECONDS", "20")
}

/// Remove the run's directory. The result names the saved settings and
/// global discovery files some module wrote in the shared roots, which
/// should be empty.
pub fn cleanup() -> List(String) {
  let dir = get(key())
  let shared =
    list.map(saved, fn(name) { dir <> "/" <> name })
    |> list.append(
      list.map(discovered, fn(name) { dir <> "/user-home/" <> name }),
    )
    |> list.filter(fn(path) {
      case read_link_info(path) {
        Ok(_) -> True
        Error(_) -> False
      }
    })
  case shared {
    [] -> Nil
    _ ->
      io.println_error(
        "a module wrote these files in the shared test home, where its saved "
        <> "settings change every other module's compositions; give it a "
        <> "private home (robot-docs/testing.md):\n  "
        <> string.join(shared, "\n  "),
      )
  }
  let _ = del_dir_r(dir)
  shared
}

fn key() -> Atom {
  atom.create("albedo_test_home")
}

@external(erlang, "os", "getpid")
fn getpid() -> Charlist

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "persistent_term", "put")
fn put(key: Atom, value: String) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get(key: Atom) -> String

@external(erlang, "file", "read_link_info")
fn read_link_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

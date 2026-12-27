//// Holds SQLite's fsync of a database or WAL file on demand, so a test can
//// show which work waits on a sync and which does not. It builds
//// albedo_sqlite_sync_gate.c once per VM and registers it as SQLite's
//// default VFS; while no gate is armed it syncs as SQLite does.

import albedo_property/poll
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/string

/// Which file's sync a gate holds.
pub type Kind {
  Main
  Wal
}

/// Builds and installs the gate before the caller opens connections, and
/// answers the marker prefix it watches.
pub fn install() -> String {
  let directory = "/tmp/albedo-sqlite-sync-" <> charlist.to_string(os_getpid())
  let prefix = directory <> "/gate"
  case is_file(directory <> "/albedo_sqlite_sync_gate.so") {
    True -> prefix
    False -> {
      let _ = make_dir(directory)
      let assert Ok(header) =
        list.find(
          [
            "build/dev/erlang/esqlite/c_src/sqlite3",
            "build/packages/esqlite/c_src/sqlite3",
          ],
          fn(dir) { is_file(dir <> "/sqlite3.h") },
        )
        as "esqlite's sqlite3.h is not under build/"
      let library = directory <> "/albedo_sqlite_sync_gate.so"
      let command =
        "cc -std=c11 -Wall -Wextra -Werror -fPIC -shared -I "
        <> root_dir()
        <> "/usr/include -I "
        <> header
        <> " test/albedo_sqlite_sync_gate.c -o "
        <> library
        <> case os_type() {
          #(_, "darwin") -> " -undefined dynamic_lookup"
          _ -> " -ldl"
        }
        <> " 2>&1; echo status:$?"
      let output = cmd(command)
      assert string.ends_with(string.trim(output), "status:0")
        as { "compiling the sync gate failed:\n" <> output }
      install_nif(directory <> "/albedo_sqlite_sync_gate", prefix)
      prefix
    }
  }
}

/// Holds the next sync of `kind` until `release`.
pub fn arm(prefix: String, kind: Kind) -> Nil {
  let _ = delete(marker(prefix, kind, "entered"))
  let _ = write_file(marker(prefix, kind, "block"), <<>>)
  Nil
}

/// Waits until a sync of `kind` is held, up to `ms`; whether one was.
pub fn entered(prefix: String, kind: Kind, ms: Int) -> Bool {
  wait_marker(marker(prefix, kind, "entered"), True, ms)
}

/// Lets the held sync go on, and waits until it has.
pub fn release(prefix: String, kind: Kind) -> Nil {
  let _ = delete(marker(prefix, kind, "block"))
  case wait_marker(marker(prefix, kind, "entered"), False, 10_000) {
    True -> Nil
    False -> panic as "a held sync did not leave the gate"
  }
}

fn wait_marker(path: String, want: Bool, ms: Int) -> Bool {
  poll.eventually(ms, 10, fn() { is_file(path) == want })
}

fn marker(prefix: String, kind: Kind, suffix: String) -> String {
  prefix
  <> case kind {
    Main -> ".main."
    Wal -> ".wal."
  }
  <> suffix
}

fn root_dir() -> String {
  charlist.to_string(code_root_dir())
}

fn cmd(command: String) -> String {
  charlist.to_string(os_cmd(charlist.from_string(command)))
}

fn os_type() -> #(atom.Atom, String) {
  let #(family, name) = os_type_raw()
  #(family, atom.to_string(name))
}

/// Loads the gate's library into this module, handing it the path of
/// esqlite's NIF, whose SQLite it wraps, and the marker prefix. A library
/// already loaded is kept.
fn install_nif(library: String, gate: String) -> Nil {
  assert ensure_loaded(atom.create("esqlite3_nif"))
    == atom_pair("module", "esqlite3_nif")
  let sqlite =
    charlist.to_string(priv_dir(atom.create("esqlite"))) <> "/esqlite3_nif.so"
  let answer = load_nif(charlist.from_string(library), #(sqlite, gate))
  let reload = case decode.run(answer, decode.at([1, 0], atom.decoder())) {
    Ok(reason) -> atom.to_string(reason) == "reload"
    Error(_) -> False
  }
  case answer == atom.to_dynamic(atom.create("ok")) || reload {
    True -> Nil
    False ->
      panic as { "loading the sync gate failed: " <> string.inspect(answer) }
  }
}

/// The library's one function, which answers `True` once it is loaded.
/// The library names this module in its `ERL_NIF_INIT`, so it replaces
/// this body.
pub fn installed() -> Bool {
  panic as "the sync gate library is not loaded"
}

fn atom_pair(first: String, second: String) -> Dynamic {
  as_dynamic(#(atom.create(first), atom.create(second)))
}

@external(erlang, "code", "ensure_loaded")
fn ensure_loaded(module: atom.Atom) -> Dynamic

@external(erlang, "code", "priv_dir")
fn priv_dir(application: atom.Atom) -> Charlist

@external(erlang, "erlang", "load_nif")
fn load_nif(path: Charlist, load_info: #(String, String)) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_dynamic(value: a) -> Dynamic

@external(erlang, "code", "root_dir")
fn code_root_dir() -> Charlist

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

@external(erlang, "os", "type")
fn os_type_raw() -> #(atom.Atom, atom.Atom)

@external(erlang, "os", "getpid")
fn os_getpid() -> Charlist

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

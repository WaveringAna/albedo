//// The one-time import of the old per-session preferences files.
////
//// Before session choices moved into the database, `picker.json` held the
//// pinned and archived session lists and an `opens` count per session, and
//// `capabilities.json` held each session's skill, instruction and MCP
//// choices under `sessions`. The fixtures in `test/fixtures/preferences-v0`
//// have the shape the old Erlang writer (`albedo_settings.erl` and
//// `albedo_settings_store.erl` at 61c43ca53^) gave them, encoded by OTP's
//// `json:encode` as that writer did, then laid out by the formatter. They
//// name four sessions that exist and one that was deleted, and carry global
//// fields that are not preferences.
////
//// The defects: a preference lost or applied to the wrong session, pin order
//// taken from anything but the list order, a choice for a deleted session
//// kept, the global fields dropped from either file, an import that runs a
//// second time, and a failed import that leaves part of its rows, sets its
//// marker, or rewrites the files so the retry has nothing to import. The
//// import runs in process against the real runtime's inventory and store;
//// a SQLite trigger fails it at each of its statements in turn.

import albedo/assembly/composition/extensions
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session/registry/session_preferences
import albedo/session/session_fixture
import albedo/support/store_fixture
import albedo_bytes/ids
import albedo_env
import albedo_file
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option
import gleam/string

const fixtures = "test/fixtures/preferences-v0"

const first = "legacy-pinned-first"

const second = "legacy-pinned-second"

const archived = "legacy-archived"

const opened = "legacy-opened"

const untouched = "legacy-untouched"

/// One session row's preference columns: id, pinned, pin order (-1 for
/// none), archived, opens, and configuration revision.
type Row =
  #(String, Int, Int, Int, Int, Int)

/// What the fixture files say, written out by hand: the deleted session's
/// pin, count and choices go nowhere, and the pins keep their list order.
/// Every session with a pin, an archive or a choice moves one revision on.
fn imported_rows() -> List(Row) {
  [
    #(archived, 0, -1, 1, 0, 1),
    #(opened, 0, -1, 0, 7, 0),
    #(first, 1, 0, 0, 3, 1),
    #(second, 1, 1, 0, 0, 1),
    #(untouched, 0, -1, 0, 0, 0),
  ]
}

fn imported_choices() -> List(#(String, String, String, Int)) {
  [
    #(archived, "instructions", "AGENTS.md", 0),
    #(archived, "mcp", "legacy-server", 1),
    #(first, "skills", "kept-skill", 1),
    #(first, "skills", "missing-legacy-skill", 0),
  ]
}

/// The files after a successful import: only their global fields.
fn remaining_picker() -> Dynamic {
  json_value("{\"thinking\":true,\"tools\":false}")
}

fn remaining_capabilities() -> Dynamic {
  json_value(
    "{\"global\":{\"mcp\":{\"global-server\":true},\"skills\":{\"global-skill\":false}}}",
  )
}

type Home {
  Home(host: runtime.Runtime, home: String, workspace: String)
}

pub fn legacy_choices_keep_selection_precedence_and_preference_order_test() -> Nil {
  use home <- with_home
  let ledger = runtime.ledger(home.host)
  let assert Ok(Nil) =
    store.writing(ledger, config.store_selection_in(
      _,
      first,
      config.Choice("extensions", "duplicate", "z-key", True),
    ))
  let assert Ok(Nil) =
    store.writing(ledger, albedo_sqlite.exec(
      "INSERT INTO session_extensions(session,name,enabled) VALUES ('legacy-pinned-first','duplicate',0)",
      on: _,
    ))
  let assert Ok(choices) = store.reading(ledger, config.choices_in(_, first))
  assert choices
    == [
      config.Choice("extensions", "duplicate", "duplicate", False),
      config.Choice("extensions", "duplicate", "z-key", True),
    ]
  let assert Ok(configuration) = store.reading(ledger, config.read_in(_, first))
  assert dict.get(configuration.selection.extensions, "duplicate") == Ok(False)
}

pub fn legacy_preferences_import_once_and_keep_global_fields_test() -> Nil {
  use home <- with_home
  let before = rows(home)
  assert session_preferences.migrate(home.home, runtime.inventory(home.host))
    == Ok(Nil)
  assert rows(home) == imported_rows()
  assert choices(home) == imported_choices()
  assert marker(home) == [1]
  assert read_json(home, "picker.json") == remaining_picker()
  assert read_json(home, "capabilities.json") == remaining_capabilities()
  // A second startup, and one that finds the old fields put back, as a
  // restored backup of the files would, both leave the import alone.
  assert session_preferences.migrate(home.home, runtime.inventory(home.host))
    == Ok(Nil)
  copy_fixtures(home)
  assert session_preferences.migrate(home.home, runtime.inventory(home.host))
    == Ok(Nil)
  assert rows(home) == imported_rows()
  assert choices(home) == imported_choices()
  assert marker(home) == [1]
  assert before != rows(home)
}

/// Each statement of the import fails in turn. The failed import changes
/// nothing, in the store or the files, and the next startup imports it all.
pub fn a_failed_preferences_import_keeps_the_files_for_its_retry_test() -> Nil {
  use #(name, trigger) <- list.each([
    #(
      "pin",
      "BEFORE UPDATE OF pinned ON sessions WHEN NEW.id='" <> second <> "'",
    ),
    #("archive", "BEFORE UPDATE OF archived ON sessions"),
    #("opens", "BEFORE UPDATE OF opens ON sessions WHEN NEW.opens=7"),
    #(
      "choice",
      "BEFORE INSERT ON session_selection WHEN NEW.preference_key='missing-legacy-skill'",
    ),
    #(
      "revision",
      "BEFORE UPDATE OF config_revision ON sessions WHEN NEW.id='"
        <> first
        <> "'",
    ),
    #("marker", "BEFORE INSERT ON session_preferences_import"),
  ])
  use home <- with_home
  let before = rows(home)
  let picker = read_bytes(home, "picker.json")
  let capabilities = read_bytes(home, "capabilities.json")
  exec(
    home,
    "CREATE TABLE IF NOT EXISTS session_preferences_import(version INTEGER PRIMARY KEY CHECK(version=1))",
  )
  exec(
    home,
    "CREATE TRIGGER fail_import "
      <> trigger
      <> " BEGIN SELECT RAISE(ABORT, 'injected import failure'); END",
  )
  let assert Error(reason) =
    session_preferences.migrate(home.home, runtime.inventory(home.host))
  assert string.contains(reason, "injected import failure") as name
  assert rows(home) == before as name
  assert choices(home) == [] as name
  assert marker(home) == [] as name
  assert read_bytes(home, "picker.json") == picker as name
  assert read_bytes(home, "capabilities.json") == capabilities as name
  exec(home, "DROP TRIGGER fail_import")
  assert session_preferences.migrate(home.home, runtime.inventory(home.host))
    == Ok(Nil)
  assert rows(home) == imported_rows() as name
  assert choices(home) == imported_choices() as name
  assert marker(home) == [1] as name
  assert read_json(home, "picker.json") == remaining_picker() as name
}

// ---- fixture home ------------------------------------------------------------

fn with_home(run: fn(Home) -> Nil) -> Nil {
  let home = temporary_directory()
  let workspace = temporary_directory()
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  list.each([first, second, archived, opened, untouched], fn(id) {
    session_fixture.create(host, id, workspace)
  })
  let fixture = Home(host, home, workspace)
  copy_fixtures(fixture)
  run(fixture)
  runtime.stop(host)
  delete_directory(home)
  delete_directory(workspace)
}

fn copy_fixtures(home: Home) -> Nil {
  list.each(["picker.json", "capabilities.json"], fn(name) {
    let assert Ok(bytes) = albedo_file.read(fixtures <> "/" <> name)
    assert write_file(albedo_file.join(home.home, name), bytes) == ok()
  })
}

fn read_bytes(home: Home, name: String) -> BitArray {
  let assert Ok(bytes) = albedo_file.read(albedo_file.join(home.home, name))
  bytes
}

fn read_json(home: Home, name: String) -> Dynamic {
  let assert Ok(text) = bit_array.to_string(read_bytes(home, name))
  json_value(text)
}

fn json_value(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

// ---- store reads -------------------------------------------------------------

fn rows(home: Home) -> List(Row) {
  let assert Ok(rows) =
    store_fixture.read(
      runtime.ledger(home.host),
      "SELECT id,pinned,coalesce(pin_order,-1),archived,opens,config_revision FROM sessions ORDER BY id",
      [],
      {
        use id <- decode.field(0, decode.string)
        use pinned <- decode.field(1, decode.int)
        use order <- decode.field(2, decode.int)
        use archived <- decode.field(3, decode.int)
        use opens <- decode.field(4, decode.int)
        use revision <- decode.field(5, decode.int)
        decode.success(#(id, pinned, order, archived, opens, revision))
      },
    )
  rows
}

fn choices(home: Home) -> List(#(String, String, String, Int)) {
  let assert Ok(rows) =
    store_fixture.read(
      runtime.ledger(home.host),
      "SELECT session,kind,preference_key,enabled FROM session_selection ORDER BY session,kind,preference_key",
      [],
      {
        use session <- decode.field(0, decode.string)
        use kind <- decode.field(1, decode.string)
        use key <- decode.field(2, decode.string)
        use enabled <- decode.field(3, decode.int)
        decode.success(#(session, kind, key, enabled))
      },
    )
  rows
}

fn marker(home: Home) -> List(Int) {
  let assert Ok(exists) =
    store_fixture.read(
      runtime.ledger(home.host),
      "SELECT name FROM sqlite_master WHERE type='table' AND name='session_preferences_import'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  case exists {
    [] -> []
    _ -> {
      let assert Ok(versions) =
        store_fixture.read(
          runtime.ledger(home.host),
          "SELECT version FROM session_preferences_import",
          [],
          decode.field(0, decode.int, decode.success),
        )
      versions
    }
  }
}

fn exec(home: Home, sql: String) -> Nil {
  let assert Ok(Nil) =
    store.query(runtime.ledger(home.host), fn(db) {
      albedo_sqlite.exec(sql, on: db)
    })
  Nil
}

// ---- files -------------------------------------------------------------------

fn temporary_directory() -> String {
  let path =
    albedo_file.join(
      albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp"),
      "session-preferences-" <> ids.random_hex(8),
    )
  assert make_dir(path) == ok()
  path
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

fn delete_directory(path: String) -> Nil {
  let _ = del_dir_r(path)
  Nil
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

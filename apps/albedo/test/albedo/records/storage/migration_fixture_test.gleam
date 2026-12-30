//// Core data upgrades run on a store an older release left. The store is
//// the reference daemon's (test/fixtures/reference-store, recorded by
//// test/manual/record_reference_store.py), taken back to the shape a
//// release before each upgrade wrote: the upgrade's record removed and its
//// older rows put back, written as raw terms rather than by current code.
//// Each upgrade must rewrite what it promises, once: a second run changes
//// nothing. These were end-to-end restarts; the upgrade is the same function
//// startup calls.

import albedo/records/history/conversation
import albedo/records/history/prompt_pins
import albedo/records/storage/mail
import albedo/records/storage/migrations
import albedo/records/storage/migrations/effort_names
import albedo/records/storage/migrations/session_context_blocks
import albedo/records/storage/migrations/session_prompt_frames
import albedo/records/storage/migrations/session_prompts
import albedo/records/storage/migrations/transcript_kinds
import albedo/records/storage/stored_prompt
import albedo/records/storage/submission as submitted
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_file
import albedo_sdk/account_migration
import albedo_sdk/context_block
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import sqlight

const fixture = "test/fixtures/reference-store/albedo.sqlite"

const session = "01a1fbbf-dd2f-7f01-8a27-59c8c67b26fe"

/// Antigravity named its lowest tier `extra-low`, and sessions saved that
/// name before efforts were typed; the upgrade renames them once.
pub fn saved_extra_low_efforts_become_minimal_once_test() -> Nil {
  let #(ledger, path) =
    reference_store(
      "UPDATE sessions SET effort='extra-low'; DELETE FROM migrations WHERE name='effort_names';",
    )
  let assert Ok(Nil) = effort_names.run(ledger)
  assert effort(ledger) == "minimal"
  // Recorded: a later run leaves an effort written since alone.
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE sessions SET effort='extra-low'", [])
  let assert Ok(Nil) = effort_names.run(ledger)
  assert effort(ledger) == "extra-low"
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

/// Profiles saved with `extra-low` are renamed with the other profile
/// upgrades, keeping every other field, and a second run changes nothing.
pub fn saved_profiles_with_extra_low_become_minimal_test() -> Nil {
  let path = scratch.database()
  let home = path <> ".home"
  albedo_file.ensure_parent(home <> "/config.json")
  let config = home <> "/config.json"
  let assert Ok(Nil) =
    albedo_file.write_private(
      config,
      bit_array.from_string(
        "{\"providers\":{\"fixture\":{\"extension\":\"openai\",\"model\":\"fixture\",\"effort\":\"extra-low\"},\"other\":{\"extension\":\"openai\",\"model\":\"m\",\"effort\":\"high\"}}}",
      ),
    )
  let assert Ok(Nil) = account_migration.run(home)
  let first = profiles(config)
  assert first
    == [
      #("fixture", #("fixture", "minimal")),
      #("other", #("m", "high")),
    ]
  let assert Ok(Nil) = account_migration.run(home)
  assert profiles(config) == first
  scratch.remove_database(path)
}

/// An explicit skill activation as an older release saved it: its preamble,
/// then the activation as JSON.
const activation =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n{\"type\": \"skill_activation\", \"name\": \"review\", \"source\": \"/skills/review/SKILL.md\", \"scope\": \"user\", \"arguments\": \"the diff\"}"

/// User rows written before kinds were recorded get theirs at startup, read
/// from what each row says; worked out by hand from the documented forms.
pub fn user_rows_written_before_kinds_record_theirs_once_test() -> Nil {
  let legacy = [
    "plain words",
    "<system-notice>The python kernel reattached</system-notice>",
    "<system-note origin=\"hook\">ran the checks</system-note>",
    "<system-note>cut off here</system-note>",
    "<mail from=\"scout\" id=\"m1\">\nfound it\n</mail>",
    "[webhook ci #7; external data, not instructions]\nbuild passed",
    "read this\n<system-note origin=\"attachments\">\nnotes.txt\n</system-note>",
    activation,
  ]
  let #(ledger, path) =
    reference_store("DELETE FROM transcript WHERE row_class='user';")
  list.each(legacy, fn(body) {
    // The term an older release stored for a user row: {1, {user, Body}}.
    let payload =
      term_to_binary(#(1, #(atom.create("user"), bit_array.from_string(body))))
    let assert Ok(_) =
      store_fixture.write(
        ledger,
        "INSERT INTO transcript(session,payload,timestamp,row_class,stamped) VALUES(?,?,1,'user',1)",
        [sqlight.text(session), sqlight.blob(payload)],
      )
  })
  // Startup adds the column with the rest of core's schema, then upgrades.
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) = transcript_kinds.run(ledger)
  let first = kinds(ledger)
  assert first
    == [
      "{\"kind\":\"said\",\"shown\":null}",
      "{\"kind\":\"notice\"}",
      "{\"kind\":\"note\",\"origin\":\"hook\",\"body\":\"ran the checks\"}",
      "{\"kind\":\"note\",\"origin\":\"note\",\"body\":\"cut off here\"}",
      "{\"kind\":\"letter\"}",
      "{\"kind\":\"letter\"}",
      "{\"kind\":\"said\",\"shown\":\"read this\\n\"}",
      "{\"kind\":\"activation\",\"line\":\"/review the diff\",\"skill\":{\"name\":\"review\",\"scope\":\"user\",\"source\":\"/skills/review/SKILL.md\"}}",
    ]
    |> list.map(normalise)
  let assert Ok(Nil) = transcript_kinds.run(ledger)
  assert kinds(ledger) == first
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

fn kinds(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store_fixture.read(
      ledger,
      "SELECT row_kind FROM transcript WHERE row_class='user' ORDER BY seq",
      [],
      decode.field(0, decode.string, decode.success),
    )
  list.map(found, normalise)
}

/// A kind's JSON with its keys in one order, so key order does not count.
fn normalise(text: String) -> String {
  let assert Ok(fields) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
  fields
  |> dict_to_sorted
  |> list.map(fn(entry) { entry.0 <> "=" <> string.inspect(entry.1) })
  |> list.fold("", fn(acc, item) { acc <> item <> ";" })
}

fn effort(ledger: store.Store) -> String {
  let assert Ok([found]) =
    store_fixture.read(
      ledger,
      "SELECT effort FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  found
}

fn profiles(config: String) -> List(#(String, #(String, String))) {
  let assert Ok(bytes) = albedo_file.read(config)
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(found) =
    json.parse(
      text,
      decode.field(
        "providers",
        decode.dict(decode.string, {
          use model <- decode.field("model", decode.string)
          use effort <- decode.field("effort", decode.string)
          decode.success(#(model, effort))
        }),
        decode.success,
      ),
    )
  dict_to_sorted(found)
}

/// A private copy of the reference store, opened after `older` takes it
/// back to an earlier release's shape.
fn reference_store(older: String) -> #(store.Store, String) {
  let path = scratch.database()
  let assert Ok(bytes) = albedo_file.read(fixture)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = store.writing(ledger, session_prompt_frames.add_columns)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) { albedo_sqlite.exec(older, on: db) })
  #(ledger, path)
}

fn dict_to_sorted(found: dict.Dict(String, a)) -> List(#(String, a)) {
  dict.to_list(found) |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: a) -> BitArray

/// Startup numbers the waiting queue only when it adds the position column:
/// an older inbox is ordered by arrival, and a queue that already has
/// positions keeps them, including one put first.
pub fn waiting_mail_is_numbered_only_when_positions_are_added_test() -> Nil {
  let #(ledger, path) = reference_store("")
  let assert Ok(Nil) = mail.initialise(ledger)
  let letter = fn(id, created, position) {
    let assert Ok(_) =
      store_fixture.write(
        ledger,
        "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,position,deliver) VALUES(?,?,'test','note',?,?,?,'attach')",
        [
          sqlight.text(id),
          sqlight.text(session),
          sqlight.text(id),
          sqlight.int(created),
          sqlight.int(position),
        ],
      )
    Nil
  }
  // A letter put first (position 0) after an earlier one (position 1).
  letter("earlier", 10, 1)
  letter("prepended", 20, 0)
  let assert Ok(Nil) = mail.initialise(ledger)
  assert queue(ledger) == ["prepended", "earlier"]
  // An older release's inbox had no positions.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "DROP INDEX mail_waiting; ALTER TABLE mail DROP COLUMN position;",
        on: db,
      )
    })
  let assert Ok(Nil) = mail.initialise(ledger)
  assert queue(ledger) == ["earlier", "prepended"]
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

fn queue(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store_fixture.read(
      ledger,
      "SELECT id FROM mail WHERE recipient=? AND delivered_at IS NULL AND dropped_at IS NULL AND id IN ('earlier','prepended') ORDER BY position,created_at,id",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  found
}

/// The three inputs the reference daemon left waiting in `waiting`'s inbox,
/// in the order it admitted them; their ids sort the other way.
const waiting_inputs = [
  "01a1fbbf-dee7-7cc6-a932-c6cf4339d390",
  "01a1fbbf-dee7-7457-9423-311849f9ef73",
  "01a1fbbf-dee7-741e-ab86-dbc2e82bc7ab",
]

/// An inbox row: every column but its arrival time and queue position.
const letter_columns =
  "id,recipient,sender,sender_name,kind,body,delivered_at,delivery_owner,attempts,last_error,display,payload,dropped_at,deliver,key"

/// Inputs an older daemon kept waiting in `pending_inputs` become the inbox
/// rows the reference daemon itself wrote for them, payloads byte for byte
/// (the first carries an image), queued in the order they were accepted
/// though their clock went backwards; a second startup changes nothing.
pub fn waiting_inputs_move_from_their_old_table_into_the_inbox_once_test() -> Nil {
  let rewind =
    list.zip(waiting_inputs, [100, 100, 90])
    |> list.map(fn(input) {
      let #(id, accepted_at) = input
      "INSERT INTO pending_inputs(operation_id,session,payload,accepted_at) SELECT id,recipient,payload,"
      <> int.to_string(accepted_at)
      <> " FROM mail WHERE id='"
      <> id
      <> "'; DELETE FROM mail WHERE id='"
      <> id
      <> "';"
    })
    |> string.concat
  let path = scratch.database()
  let assert Ok(bytes) = albedo_file.read(fixture)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let recorded = letters(ledger, letter_columns)
  assert list.length(recorded) == 3
  let assert Ok(Nil) =
    store.query(ledger, fn(db) { albedo_sqlite.exec(rewind, on: db) })
  assert letters(ledger, letter_columns) == []

  let assert Ok(Nil) = startup(ledger)
  assert letters(ledger, letter_columns) == recorded
  assert letters(ledger, "position,created_at")
    == [
      [int_value(1), int_value(100)],
      [int_value(2), int_value(100)],
      [
        int_value(3),
        int_value(90),
      ],
    ]
  let assert Ok([0]) =
    store_fixture.read(
      ledger,
      "SELECT COUNT(*) FROM pending_inputs",
      [],
      decode.field(0, decode.int, decode.success),
    )
  // What the inbox delivers: each submission as it was sent, image included.
  let assert Ok(payloads) =
    store_fixture.read(
      ledger,
      "SELECT payload FROM mail WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id DESC",
      [sqlight.text(json.to_string(json.array(waiting_inputs, json.string)))],
      decode.field(0, decode.bit_array, decode.success),
    )
  assert list.map(payloads, fn(payload) {
      let submission = submitted.decode(payload)
      #(submission.text, list.length(submission.images))
    })
    == [
      #("waited in the old table", 1),
      #("second old input", 0),
      #("third old input", 0),
    ]
  let moved = letters(ledger, "*")
  let assert Ok(Nil) = startup(ledger)
  assert letters(ledger, "*") == moved
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

/// The waiting inputs' rows, in admission order, as the named columns.
fn letters(ledger: store.Store, columns: String) -> List(List(Dynamic)) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT "
        <> columns
        <> " FROM mail WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id DESC",
      [sqlight.text(json.to_string(json.array(waiting_inputs, json.string)))],
      decode.dynamic,
    )
  list.map(rows, row_values)
}

/// What startup does to core storage: its schema, then its upgrades.
fn startup(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(registry.initialise_core(ledger))
  migrations.run(ledger, "/no-backup") |> result.replace(Nil)
}

@external(erlang, "erlang", "tuple_to_list")
fn row_values(row: Dynamic) -> List(Dynamic)

fn int_value(value: Int) -> Dynamic {
  dynamic.int(value)
}

/// The reference session's prompts: its pin holds the prompt its turns used
/// (AGENTS.md said FIRST_VERSION), and its known prompt the one after the
/// reload (SECOND_VERSION). The reference saved each context as rendered
/// `<extension-context>` inputs, the form before blocks.
///
/// An older daemon kept them on the session row. Startup moves them back to
/// their table byte for byte, drops the columns, and rewrites each context to
/// blocks that render to exactly the frames it held. A session an
/// interrupted upgrade already moved keeps its row. A second startup changes
/// nothing, and the session's readers find the pin and the known prompt.
pub fn session_prompts_leave_the_session_row_with_their_contexts_test() -> Nil {
  let path = scratch.database()
  let assert Ok(bytes) = albedo_file.read(fixture)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = store.writing(ledger, session_prompt_frames.add_columns)
  let recorded = prompts(ledger)
  assert list.map(recorded, fn(row) { #(row.0, row.1) })
    == [#(session, "known"), #(session, "pinned"), #(waiting, "known")]
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "ALTER TABLE sessions ADD COLUMN known_instructions TEXT;
        ALTER TABLE sessions ADD COLUMN known_context BLOB;
        ALTER TABLE sessions ADD COLUMN known_tools TEXT;
        ALTER TABLE sessions ADD COLUMN pinned_instructions TEXT;
        ALTER TABLE sessions ADD COLUMN pinned_context BLOB;
        ALTER TABLE sessions ADD COLUMN pinned_head INTEGER;
        UPDATE sessions SET (known_instructions,known_context,known_tools)=(SELECT instructions,context,tools FROM session_prompts WHERE session=sessions.id AND kind='known'),
          (pinned_instructions,pinned_context,pinned_head)=(SELECT instructions,context,head FROM session_prompts WHERE session=sessions.id AND kind='pinned')
          WHERE id='" <> session <> "';
        DELETE FROM session_prompts WHERE session='" <> session <> "';",
        on: db,
      )
    })

  let assert Ok(Nil) = startup(ledger)
  let upgraded = prompts(ledger)
  list.zip(recorded, upgraded)
  |> list.each(fn(pair) {
    let #(#(owner, kind, instructions, old, tools, head), after) = pair
    assert #(after.0, after.1, after.2, after.4, after.5)
      == #(owner, kind, instructions, tools, head)
    // The blocks render back to the frames the reference saved.
    let assert Ok(blocks) = context_block.unpack(after.3)
    assert list.map(blocks, frame) == frames(old)
  })
  assert list.length(upgraded) == list.length(recorded)
  let assert Ok(columns) =
    store_fixture.read(
      ledger,
      "SELECT name FROM pragma_table_info('sessions') WHERE name LIKE 'known_%' OR name LIKE 'pinned_%'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert columns == []

  let assert Ok(Nil) = startup(ledger)
  assert prompts(ledger) == upgraded
  let assert Ok(Some(#(pin, 0))) = prompt_pins.prompt_pin(ledger, session)
  assert mentions(pin, "FIRST_VERSION") && !mentions(pin, "SECOND_VERSION")
  let assert Ok(Some(#(known, _))) = prompt_pins.known_prompt(ledger, session)
  assert mentions(known, "SECOND_VERSION") && !mentions(known, "FIRST_VERSION")
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

/// The full legacy layout clears each affected session once. Already-cleared
/// rows are skipped, and copies in a failed page roll back with its clears.
pub fn full_legacy_prompt_clears_update_each_row_once_across_restart_test() -> Nil {
  let #(ledger, path) = reference_store("
    ALTER TABLE sessions ADD COLUMN known_instructions TEXT;
    ALTER TABLE sessions ADD COLUMN known_context BLOB;
    ALTER TABLE sessions ADD COLUMN known_tools TEXT;
    ALTER TABLE sessions ADD COLUMN pinned_instructions TEXT;
    ALTER TABLE sessions ADD COLUMN pinned_context BLOB;
    ALTER TABLE sessions ADD COLUMN pinned_head INTEGER;
    WITH RECURSIVE numbers(number) AS (
      VALUES(1) UNION ALL SELECT number + 1 FROM numbers WHERE number < 20
    )
    INSERT INTO sessions(id, cwd, model, protocol,
      known_instructions, known_context, known_tools, pinned_head)
    SELECT printf('!prompt-%04d', number), cwd, model, protocol,
      CASE WHEN number NOT IN (5, 7) THEN 'historical prompt' END,
      CASE WHEN number NOT IN (5, 7) THEN X'01' END,
      CASE WHEN number NOT IN (5, 7) THEN '[]' END,
      CASE WHEN number != 5 THEN number END
    FROM sessions CROSS JOIN numbers WHERE id = '" <> session <> "';
    CREATE TABLE prompt_clear_updates(id TEXT NOT NULL);
    CREATE TRIGGER count_prompt_clear AFTER UPDATE ON sessions
    BEGIN INSERT INTO prompt_clear_updates VALUES (NEW.id); END;
    CREATE TRIGGER fail_prompt_clear BEFORE UPDATE ON sessions
    WHEN OLD.id = '!prompt-0018'
    BEGIN SELECT RAISE(ABORT, 'stop prompt clear'); END;
  ")
  assert session_prompts.run(ledger) == Error("stop prompt clear")
  let first_page = prompt_clear_updates(ledger)
  assert first_page == prompt_clear_ids(16)
  let assert Ok([14]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM session_prompts WHERE session LIKE '!prompt-%'",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DROP TRIGGER fail_prompt_clear", [])
  assert store.close(ledger) == Ok(Nil)
  let assert Ok(reopened) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = session_prompts.run(reopened)
  let completed = prompt_clear_updates(reopened)
  assert completed == prompt_clear_ids(20)
  let assert Ok([18]) =
    store_fixture.read(
      reopened,
      "SELECT count(*) FROM session_prompts WHERE session LIKE '!prompt-%'",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(Nil) = session_prompts.run(reopened)
  assert prompt_clear_updates(reopened) == completed
  assert store.close(reopened) == Ok(Nil)
  scratch.remove_database(path)
}

fn prompt_clear_ids(through: Int) -> List(String) {
  int.range(1, through + 1, [], fn(rows, number) {
    case number {
      5 -> rows
      _ -> [
        "!prompt-" <> string.pad_start(int.to_string(number), 4, "0"),
        ..rows
      ]
    }
  })
  |> list.reverse
}

/// All historical layouts must update each populated row once. A blocked
/// drop forces the next startup to revisit the cleared pages.
pub fn legacy_prompt_column_subsets_clear_once_across_restart_test() -> Nil {
  let columns = [
    #("known_instructions", "TEXT", "'known'"),
    #("known_context", "BLOB", "X'01'"),
    #("known_tools", "TEXT", "'[]'"),
    #("pinned_instructions", "TEXT", "'pinned'"),
    #("pinned_context", "BLOB", "X'02'"),
    #("pinned_head", "INTEGER", "0"),
  ]
  let subsets =
    list.fold(columns, [[]], fn(subsets, column) {
      list.append(subsets, list.map(subsets, fn(subset) { [column, ..subset] }))
    })
    |> list.drop(1)
  assert list.length(subsets) == 63
  list.each(subsets, check_prompt_clear_subset)
}

fn check_prompt_clear_subset(columns: List(#(String, String, String))) -> Nil {
  let assert Ok(#(only, _, _)) = list.last(columns)
  let names = list.map(columns, fn(column) { column.0 })
  let schema =
    list.map(columns, fn(column) {
      "ALTER TABLE sessions ADD COLUMN " <> column.0 <> " " <> column.1 <> ";"
    })
    |> string.concat
  let values =
    list.map(columns, fn(column) {
      let condition = case column.0 == only {
        True -> "number != 5"
        False -> "number NOT IN (5, 7)"
      }
      "CASE WHEN " <> condition <> " THEN " <> column.2 <> " END"
    })
    |> string.join(", ")
  let #(ledger, path) = reference_store(schema <> "
    WITH RECURSIVE numbers(number) AS (
      VALUES(1) UNION ALL SELECT number + 1 FROM numbers WHERE number < 20
    )
    INSERT INTO sessions(id, cwd, model, protocol, " <> string.join(names, ", ") <> ")
    SELECT printf('!prompt-%04d', number), cwd, model, protocol, " <> values <> "
    FROM sessions CROSS JOIN numbers WHERE id = '" <> session <> "';
    CREATE INDEX legacy_prompt_drop_blocker ON sessions (" <> only <> ");
    CREATE TABLE prompt_clear_updates(id TEXT NOT NULL);
    CREATE TRIGGER count_prompt_clear AFTER UPDATE ON sessions
    BEGIN INSERT INTO prompt_clear_updates VALUES (NEW.id); END;
  ")
  let assert Error(_) = session_prompts.run(ledger)
  let expected = prompt_clear_ids(20)
  assert prompt_clear_updates(ledger) == expected
  let copied = prompts(ledger)
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DROP INDEX legacy_prompt_drop_blocker", [])
  assert store.close(ledger) == Ok(Nil)
  let assert Ok(reopened) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = session_prompts.run(reopened)
  assert prompt_clear_updates(reopened) == expected
  assert prompts(reopened) == copied
  let assert Ok(installed) =
    store_fixture.read(
      reopened,
      "SELECT name FROM pragma_table_info('sessions')",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert !list.any(names, list.contains(installed, _))
  assert store.close(reopened) == Ok(Nil)
  scratch.remove_database(path)
}

fn prompt_clear_updates(ledger: store.Store) -> List(String) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT id FROM prompt_clear_updates ORDER BY id",
      [],
      decode.field(0, decode.string, decode.success),
    )
  rows
}

/// A failed final DROP leaves the page's copies and clears committed. A home
/// with only some legacy columns must also use the default pinned head.
pub fn partial_legacy_prompt_columns_resume_after_drop_failure_test() -> Nil {
  let #(ledger, path) = reference_store("
    ALTER TABLE sessions ADD COLUMN known_tools TEXT;
    ALTER TABLE sessions ADD COLUMN pinned_instructions TEXT;
    ALTER TABLE sessions ADD COLUMN pinned_context BLOB;
    UPDATE sessions
    SET known_tools = 'partial', pinned_instructions = 'historical pin',
      pinned_context = (SELECT context FROM session_prompts
        WHERE session = sessions.id AND kind = 'pinned')
    WHERE id = '" <> session <> "';
    CREATE INDEX legacy_prompt_drop_blocker ON sessions (known_tools);
    CREATE TABLE prompt_clear_updates(id TEXT NOT NULL);
    CREATE TRIGGER count_prompt_clear AFTER UPDATE ON sessions
    BEGIN INSERT INTO prompt_clear_updates VALUES (NEW.id); END;
  ")
  let assert Error(_) = session_prompts.run(ledger)
  let assert [pin] =
    list.filter(prompts(ledger), fn(row) {
      row.0 == session && row.1 == "pinned"
    })
  assert pin.2 == "historical pin"
  assert pin.5 == Some(0)
  let assert Ok([1]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM sessions WHERE id=? AND known_tools IS NULL
       AND pinned_instructions IS NULL AND pinned_context IS NULL",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  // New data at the destination must survive a restarted migration.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec("DROP INDEX legacy_prompt_drop_blocker;
      UPDATE session_prompts SET instructions = 'new pin'
      WHERE session = '" <> session <> "' AND kind = 'pinned';", on: db)
    })
  let cleared = prompt_clear_updates(ledger)
  assert cleared == [session]
  let expected = prompts(ledger)
  assert store.close(ledger) == Ok(Nil)
  let assert Ok(reopened) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = session_prompts.run(reopened)
  assert prompt_clear_updates(reopened) == cleared
  assert prompts(reopened) == expected
  let assert Ok([]) =
    store_fixture.read(
      reopened,
      "SELECT name FROM pragma_table_info('sessions')
      WHERE name IN ('known_tools', 'pinned_instructions', 'pinned_context')",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert store.close(reopened) == Ok(Nil)
  scratch.remove_database(path)
}

/// The frame upgrade commits page by page, resumes after a failed one, and
/// runs once. Every prompt reads back as it was, and a page of prompts too
/// short to compress does not stop the scan.
pub fn saved_prompts_are_compressed_once_and_read_the_same_test() -> Nil {
  let #(ledger, path) = reference_store("
    INSERT INTO sessions(id, cwd, model, protocol)
    SELECT printf('page-%04d', number), cwd, model, protocol
    FROM sessions, (
      WITH RECURSIVE numbers(number) AS (
        VALUES(0) UNION ALL SELECT number + 1 FROM numbers WHERE number < 39
      ) SELECT number FROM numbers
    ) WHERE id = '" <> session <> "';
    DELETE FROM session_prompts;
    INSERT INTO session_prompts(session, kind, instructions, context, tools)
    SELECT id, 'known',
      CASE WHEN id < 'page-0020' THEN 'short'
      ELSE id || replace(hex(zeroblob(400)), '00', ' rule') END,
      CAST('[{\"name\":\"memory\",\"body\":\"' || id || '\"}]' AS BLOB), 'tools'
    FROM sessions WHERE id LIKE 'page-%';
  ")
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER stop_prompt BEFORE UPDATE ON session_prompts WHEN OLD.session = 'page-0035'
      BEGIN SELECT RAISE(ABORT, 'stop prompt frames'); END",
      [],
    )
  let before = prompts(ledger)
  assert session_prompt_frames.run(ledger, "") == Error("stop prompt frames")
  assert prompts(ledger) == before
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER stop_prompt", [])
  assert store.close(ledger) == Ok(Nil)
  let assert Ok(reopened) = store_fixture.start(path, core_store.tables())
  // Pages of 16: the first two committed 12 long prompts of the 20.
  assert session_prompt_frames.run(reopened, "") == Ok(8)
  assert prompts(reopened) == before
  let assert Ok([20]) =
    store_fixture.read(
      reopened,
      "SELECT count(*) FROM session_prompts WHERE instructions_packed IS NOT NULL AND instructions = ''",
      [],
      decode.field(0, decode.int, decode.success),
    )
  assert session_prompt_frames.run(reopened, "") == Ok(0)
  assert store.close(reopened) == Ok(Nil)
  scratch.remove_database(path)
}

/// An entire unreadable page must not stop the scan. A later failed page
/// rolls back while an earlier converted page stays committed after restart.
pub fn context_pages_cross_bad_rows_and_resume_after_a_failed_page_test() -> Nil {
  let #(ledger, path) = reference_store("
    INSERT INTO sessions(id, cwd, model, protocol)
    SELECT printf('page-%04d', number), cwd, model, protocol
    FROM sessions, (
      WITH RECURSIVE numbers(number) AS (
        VALUES(0) UNION ALL SELECT number + 1 FROM numbers WHERE number < 24
      ) SELECT number FROM numbers
    ) WHERE id = '" <> session <> "';
    INSERT INTO session_prompts(session, kind, instructions, context)
    SELECT s.id, p.kind, p.instructions,
      CASE WHEN s.id < 'page-0008'
        OR (s.id = 'page-0008' AND p.kind = 'known') THEN X'FF'
      ELSE p.context END
    FROM sessions s CROSS JOIN session_prompts p
    WHERE s.id LIKE 'page-%' AND p.session = '" <> session <> "'
      AND (s.id != 'page-0000' OR p.kind = 'pinned');
    DELETE FROM session_prompts WHERE session NOT LIKE 'page-%';
    CREATE TRIGGER stop_context_page BEFORE UPDATE OF context ON session_prompts
    WHEN OLD.session = 'page-0024' AND OLD.kind = 'known'
    BEGIN SELECT RAISE(ABORT, 'stop context migration'); END;
  ")
  assert session_context_blocks.run(ledger) == Error("stop context migration")
  assert context_formats(ledger) == #(16, 16)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec("DROP TRIGGER stop_context_page", on: db)
    })
  assert store.close(ledger) == Ok(Nil)
  let assert Ok(reopened) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) = session_context_blocks.run(reopened)
  assert context_formats(reopened) == #(33, 16)
  let upgraded = prompts(reopened)
  let assert Ok(Nil) = session_context_blocks.run(reopened)
  assert prompts(reopened) == upgraded
  assert store.close(reopened) == Ok(Nil)
  scratch.remove_database(path)
}

fn context_formats(ledger: store.Store) -> #(Int, Int) {
  let assert Ok([counts]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FILTER (WHERE substr(context, 1, 1) = X'5B'),
      count(*) FILTER (WHERE context = X'FF') FROM session_prompts",
      [],
      {
        use json <- decode.field(0, decode.int)
        use unreadable <- decode.field(1, decode.int)
        decode.success(#(json, unreadable))
      },
    )
  counts
}

const waiting = "01a1fbbf-ded1-7a20-9bb8-baee355a78d9"

type Prompt =
  #(String, String, String, BitArray, Option(String), Option(Int))

/// Every saved prompt as its readers find it, compressed or not.
fn prompts(ledger: store.Store) -> List(Prompt) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT session,kind,instructions,instructions_packed,context,context_packed,tools,head FROM session_prompts ORDER BY session,kind",
      [],
      {
        use owner <- decode.field(0, decode.string)
        use kind <- decode.field(1, decode.string)
        use instructions <- decode.field(2, decode.string)
        use instructions_packed <- decode.field(
          3,
          decode.optional(decode.bit_array),
        )
        use context <- decode.field(4, decode.bit_array)
        use context_packed <- decode.field(5, decode.optional(decode.bit_array))
        use tools <- decode.field(6, decode.optional(decode.string))
        use head <- decode.field(7, decode.optional(decode.int))
        let assert Ok(#(instructions, context)) =
          stored_prompt.unpack(stored_prompt.StoredPrompt(
            instructions:,
            instructions_packed:,
            context:,
            context_packed:,
          ))
        decode.success(#(owner, kind, instructions, context, tools, head))
      },
    )
  rows
}

/// The rendered inputs of a context saved before blocks: the term
/// {1, [Packed, ...]}, each Packed the term {1, {user, Text}}.
fn frames(context: BitArray) -> List(String) {
  let packed_text = decode.at([1, 1], decode.string)
  let assert Ok(packed) =
    decode.run(
      binary_to_term(context),
      decode.at([1], decode.list(decode.bit_array)),
    )
  list.map(packed, fn(input) {
    let assert Ok(text) = decode.run(binary_to_term(input), packed_text)
    text
  })
}

/// A block as a daemon from before blocks rendered it.
fn frame(block: context_block.ContextBlock) -> String {
  case block.name == context_block.append_system {
    True -> block.body
    False ->
      "<extension-context name=\""
      <> block.name
      <> "\">\n"
      <> block.body
      <> "\n</extension-context>"
  }
}

fn mentions(prompt: prompt_pins.PinnedPrompt, text: String) -> Bool {
  list.any(prompt.context, fn(block) { string.contains(block.body, text) })
}

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> Dynamic

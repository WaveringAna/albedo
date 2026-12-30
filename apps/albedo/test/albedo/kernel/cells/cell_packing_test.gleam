import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/kernel/journal
import albedo/kernel/migrations/cell_packing
import albedo/kernel/protocol/cell_status
import albedo/records/history/conversation
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/store_fixture as fixture
import albedo_model as types
import albedo_protect
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/transcript_codec
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import sqlight

fn result(id: String, output: String) -> python.Outcome {
  python.Outcome(
    id,
    cell_status.Succeeded,
    output,
    "value",
    False,
    [],
    [],
    Some(0.25),
  )
}

fn reply(id: String, output: String) -> types.Input {
  let text =
    json.object([
      #("cell_id", json.string(id)),
      #("output", json.string(output)),
    ])
  types.ToolOutput("call", json.to_string(text), [])
}

pub fn a_rewrite_or_rewind_keeps_the_journals_original_output_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let db = runtime.ledger(host)
  let scope = storage.host(db)
  let assert Ok(_) = cell_packing.run(db)
  let source = string.repeat("print(1)\n", 200)
  let output = string.repeat("quoted \"output\"\n", 500)
  let assert Ok(id) = journal.begin(scope, "s", source)
  let assert Ok(_) = journal.mark_started(scope, id, None)
  assert journal.unfinished(scope, "s") == Ok([#(id, source)])
  let saved = result(id, output)
  let assert Ok(_) = journal.finish(scope, id, Ok(saved))
  let assert Ok(original) = journal.get(scope, id)
  let assert Ok(_) =
    conversation.commit(
      db,
      "s",
      [reply(id, output <> "different"), reply(id, output)],
      session_info.Idle,
    )
  let assert Ok([2]) =
    fixture.read(
      db,
      "SELECT output_seq FROM cells WHERE source='' AND source_frame IS NOT NULL",
      [],
      decode.field(0, decode.int, decode.success),
    )
  assert journal.get(scope, id) == Ok(original)
  let assert Ok(_) =
    fixture.write(db, "UPDATE transcript SET payload=? WHERE seq=2", [
      sqlight.blob(transcript_codec.pack(types.User("changed"))),
    ])
  assert journal.get(scope, id) == Ok(original)
  let assert Ok(_) = fixture.write(db, "DELETE FROM transcript", [])
  assert journal.recent(scope, "s", 1) == Ok([original])
  let assert Ok(edited) =
    journal.prepare(scope, id, [#(source, source <> "pass")], True)
  assert edited.source == source <> "pass"
  assert journal.get(scope, edited.id) == Ok(edited)
}

pub fn old_cells_share_only_matching_output_and_detach_on_delete_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let db = runtime.ledger(host)
  let scope = storage.host(db)
  let source = string.repeat("print('source')\n", 100)
  let output = string.repeat("legacy output", 100)
  let saved = result("s/call", output)
  let assert Ok(_) =
    conversation.commit(db, "s", [reply(saved.id, output)], session_info.Idle)
  let assert Ok(_) =
    fixture.write(
      db,
      "INSERT INTO cells(id,session,source,status,payload) VALUES('s/call','s',?,'finished',?)",
      [sqlight.text(source), sqlight.blob(cell_codec.pack(Ok(saved)))],
    )
  let assert Ok(_) = cell_packing.run(db)
  assert cell_packing.run(db) == Ok(0)
  let assert Ok([1]) =
    fixture.read(
      db,
      "SELECT output_seq FROM cells WHERE source_frame IS NOT NULL",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(_) = fixture.write(db, "DELETE FROM transcript", [])
  let assert Ok(cell) = journal.find_call(scope, saved.id)
  assert cell.outcome == Some(Ok(saved))
  assert cell.source == source
  let assert Ok(_) = fixture.write(db, "UPDATE cells SET output_copy=NULL", [])
  let assert Error(_) = journal.get(scope, saved.id)
  Nil
}

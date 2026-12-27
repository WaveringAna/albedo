//// Runtime kernels can prepare without a conversation row. Distinguish that
//// absence from a broken storage query without starting a kernel or daemon,
//// and read prompt values saved before they had their own shape.

import albedo/records/storage/sessions/session_prompts
import albedo_sdk/compaction_prompt
import albedo_sdk/prompts
import albedo_sdk/session_info
import albedo_sqlite
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

pub fn unrecorded_runtime_has_no_prompts_but_storage_errors_propagate_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let broken = session_prompts.read_in(db, "unrecorded")
  let assert Ok(Nil) =
    albedo_sqlite.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, persona_snapshot TEXT);",
      on: db,
    )
  let unrecorded = session_prompts.read_in(db, "unrecorded")
  let assert Ok(Nil) = albedo_sqlite.close(db)
  should.be_error(broken)
  should.equal(unrecorded, Ok(None))
}

/// Regression for sessions saved before prompt values: the row holds a
/// whole persona definition and its catalog metadata. Both still read as a
/// prompt value with the stored instructions, compaction policy and
/// provenance, without the catalog the persona came from.
pub fn a_legacy_persona_snapshot_reads_as_its_prompt_value_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) =
    albedo_sqlite.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, persona_snapshot TEXT, persona_metadata TEXT);",
      on: db,
    )
  let metadata = [
    #("id", json.string("removed-guide")),
    #("revision", json.int(7)),
    #("name", json.string("Legacy Guide")),
    #("description", json.string("")),
    #("workspace", json.string("/ws")),
    #("model", json.null()),
    #("effort", json.null()),
    #("source", json.string("/ws/.albedo/personas/removed-guide.md")),
  ]
  let snapshot =
    json.object([
      #("instructions", json.string("LEGACY_STORED_INSTRUCTION")),
      #("includes", json.array([], json.string)),
      #("archived", json.bool(True)),
      #(
        "compaction",
        json.object([
          #("mode", json.string("replace_system")),
          #("instructions", json.string("LEGACY_STORED_COMPACTION")),
        ]),
      ),
      ..metadata
    ])
  let assert Ok(Nil) =
    sqlight.query(
      "INSERT INTO sessions VALUES ('legacy', ?, ?)",
      on: db,
      with: [
        sqlight.text(json.to_string(snapshot)),
        sqlight.text(json.to_string(json.object(metadata))),
      ],
      expecting: decode.success(Nil),
    )
    |> result.replace(Nil)
  let source =
    prompts.Source(
      "Legacy Guide",
      "/ws/.albedo/personas/removed-guide.md",
      Some("/ws"),
      Some("removed-guide"),
      Some(7),
    )
  let assert Ok(Some(session_info.PromptSnapshot(
    Some(prompts.PromptSet(Some(system), compaction, sources)),
    Some("Legacy Guide"),
  ))) = session_prompts.read_in(db, "legacy")
  assert string.contains(system, "LEGACY_STORED_INSTRUCTION")
  assert compaction
    == Some(compaction_prompt.Policy(
      compaction_prompt.ReplaceSystem,
      "LEGACY_STORED_COMPACTION",
    ))
  assert sources == [source]
  assert session_prompts.read_metadata_record_in(db, "legacy")
    == Ok(
      Some(session_prompts.MetadataRecord(
        Some(prompts.Metadata(True, True, [source])),
        Some("Legacy Guide"),
      )),
    )
  let assert Ok(Nil) = albedo_sqlite.close(db)
  Nil
}

//// Immutable prompt snapshots belong to sessions, not live catalogs.

import albedo/generated/sql/records/storage/sessions/session_personas_sql
import albedo_sdk/personas
import albedo_sdk/prompts
import albedo_sdk/session_info.{type PromptSnapshot, PromptSnapshot}
import albedo_sdk/store
import albedo_sqlite
import albedo_wire
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub fn read(
  ledger: store.Store,
  session: String,
) -> Result(Option(PromptSnapshot), String) {
  store.reading(ledger, read_in(_, session))
}

pub fn read_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(PromptSnapshot), String) {
  use raw <- result.try(
    session_personas_sql.read_snapshot(db:, session:)
    |> albedo_sqlite.optional_first
    |> result.map(option.flatten),
  )
  case raw {
    None -> Ok(None)
    Some(raw) -> decode_snapshot(raw) |> result.map(Some)
  }
}

fn decode_snapshot(raw: String) -> Result(PromptSnapshot, String) {
  case json.parse(raw, snapshot_decoder()) {
    Ok(value) -> Ok(value)
    Error(_) ->
      json.parse(raw, personas.definition_decoder())
      |> result.map(legacy_snapshot)
      |> result.replace_error("invalid pinned prompt snapshot")
  }
}

fn snapshot_decoder() -> decode.Decoder(PromptSnapshot) {
  albedo_wire.closed(["prompts", "assistant_name"], {
    use prompt_value <- decode.optional_field(
      "prompts",
      None,
      decode.optional(prompts.stored_decoder()),
    )
    use identity <- decode.optional_field(
      "assistant_name",
      None,
      decode.optional(decode.string),
    )
    decode.success(PromptSnapshot(prompt_value, identity))
  })
}

fn legacy_snapshot(value: personas.Definition) -> session_info.PromptSnapshot {
  let resolved = personas.to_prompts(value)
  let system = case resolved.system {
    Some(instructions) ->
      Some(
        "\nYour selected persona is "
        <> value.name
        <> ". Follow this persona's identity and behavior instead of conflicting identity preferences in workspace conventions; keep the project's technical and workflow conventions.\n\n"
        <> instructions,
      )
    None -> None
  }
  PromptSnapshot(
    Some(prompts.PromptSet(system, resolved.compaction, resolved.sources)),
    Some(value.name),
  )
}

pub type MetadataRecord {
  MetadataRecord(
    prompts: Option(prompts.Metadata),
    assistant_name: Option(String),
  )
}

pub fn read_metadata_record_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(MetadataRecord), String) {
  use raw <- result.try(read_metadata_raw_in(db, session))
  case raw {
    None -> Ok(None)
    Some(raw) ->
      case json.parse(raw, metadata_decoder()) {
        Ok(value) -> Ok(Some(value))
        Error(_) -> {
          use legacy <- result.try(
            json.parse(raw, personas.metadata_decoder())
            |> result.replace_error("invalid pinned prompt metadata"),
          )
          use has_compaction <- result.try(
            session_personas_sql.read_legacy_compaction(db:, session:)
            |> albedo_sqlite.first(missing: "session not found"),
          )
          use value <- result.try(legacy_metadata(legacy, has_compaction != 0))
          Ok(Some(value))
        }
      }
  }
}

pub fn read_metadata_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(prompts.Metadata), String) {
  read_metadata_record_in(db, session)
  |> result.map(option.then(_, fn(value) { value.prompts }))
}

pub fn read_assistant_name_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  use raw <- result.try(read_metadata_raw_in(db, session))
  case raw {
    None -> Ok(None)
    Some(raw) ->
      decode_metadata(raw, False)
      |> result.map(fn(value) { value.assistant_name })
  }
}

fn read_metadata_raw_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  session_personas_sql.read_metadata(db:, session:)
  |> albedo_sqlite.first(missing: "session not found")
}

pub fn historical_name(raw: String) -> Result(Option(String), String) {
  decode_metadata(raw, False)
  |> result.map(fn(value) { value.assistant_name })
}

/// Decode stored prompt metadata from `sessions.persona_metadata` using a
/// precomputed legacy compaction flag.
pub fn decode_metadata_with_legacy(
  raw_metadata: Option(String),
  has_legacy_compaction: Bool,
) -> Result(Option(MetadataRecord), String) {
  case raw_metadata {
    None -> Ok(None)
    Some(raw) -> decode_metadata(raw, has_legacy_compaction) |> result.map(Some)
  }
}

fn decode_metadata(
  raw: String,
  legacy_has_compaction: Bool,
) -> Result(MetadataRecord, String) {
  case json.parse(raw, metadata_decoder()) {
    Ok(value) -> Ok(value)
    Error(_) ->
      case json.parse(raw, personas.metadata_decoder()) {
        Ok(value) -> legacy_metadata(value, legacy_has_compaction)
        Error(_) -> Error("invalid pinned prompt metadata")
      }
  }
}

fn metadata_decoder() -> decode.Decoder(MetadataRecord) {
  albedo_wire.closed(["prompts", "assistant_name"], {
    use prompt_value <- decode.optional_field(
      "prompts",
      None,
      decode.optional(prompts.stored_metadata_decoder()),
    )
    use identity <- decode.optional_field(
      "assistant_name",
      None,
      decode.optional(decode.string),
    )
    decode.success(MetadataRecord(prompt_value, identity))
  })
}

fn legacy_metadata(
  value: personas.Metadata,
  has_compaction: Bool,
) -> Result(MetadataRecord, String) {
  let metadata =
    prompts.Metadata(True, has_compaction, [
      prompts.Source(
        value.name,
        value.source,
        Some(value.workspace),
        Some(value.id),
        Some(value.revision),
      ),
    ])
  use metadata <- result.try(prompts.validate_stored_metadata(metadata))
  Ok(MetadataRecord(Some(metadata), Some(value.name)))
}

/// Bind the resolved values and their identity in the session transaction.
pub fn bind_in(
  db: sqlight.Connection,
  session: String,
  selected: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(Nil, String) {
  use _ <- result.try(save_snapshot(db, session, selected, assistant_name))
  session_personas_sql.seed(db:, session:)
}

fn save_snapshot(
  db: sqlight.Connection,
  session: String,
  selected: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(Nil, String) {
  session_personas_sql.bind_snapshot(
    db:,
    session:,
    snapshot: case selected, assistant_name {
      None, None -> None
      _, _ ->
        Some(
          json.object([
            #("prompts", json.nullable(selected, prompts.encode)),
            #("assistant_name", json.nullable(assistant_name, json.string)),
          ])
          |> json.to_string,
        )
    },
    metadata: case selected, assistant_name {
      None, None -> None
      _, _ ->
        Some(
          json.object([
            #(
              "prompts",
              json.nullable(
                option.map(selected, prompts.metadata),
                prompts.encode_metadata,
              ),
            ),
            #("assistant_name", json.nullable(assistant_name, json.string)),
          ])
          |> json.to_string,
        )
    },
  )
}

/// Record after appending the switch note, in the configuration transaction.
pub fn switch_in(
  db: sqlight.Connection,
  session: String,
  selected: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(Nil, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session:))
  use _ <- result.try(save_snapshot(db, session, selected, assistant_name))
  session_personas_sql.record_switch(db:, session:)
}

/// Restore the kept prefix's identity before discarding its future boundaries.
pub fn rewind_in(
  db: sqlight.Connection,
  session: String,
  through: Int,
) -> Result(Bool, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session:))
  use selected <- result.try(
    session_personas_sql.rewind_target(db:, session:, through:)
    |> albedo_sqlite.first(missing: "prompt boundary not found"),
  )
  use _ <- result.try(session_personas_sql.restore_snapshot(
    db:,
    session:,
    snapshot: selected.snapshot,
    metadata: selected.metadata,
    increment: selected.changed,
  ))
  use _ <- result.try(session_personas_sql.delete_after(db:, session:, through:))
  Ok(selected.changed != 0)
}

/// Copy boundaries after transcript sequence numbers have been reassigned.
pub fn copy_at_in(
  db: sqlight.Connection,
  source: String,
  target: String,
  checkpoint: Int,
) -> Result(Nil, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session: source))
  use _ <- result.try(session_personas_sql.copy_current(
    db:,
    source:,
    target:,
    checkpoint:,
  ))
  use _ <- result.try(session_personas_sql.copy_initial(
    db:,
    source:,
    target:,
    checkpoint:,
  ))
  session_personas_sql.copy_boundaries(db:, source:, target:, checkpoint:)
}

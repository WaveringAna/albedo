//// Resolved, reusable prompt values. Sources describe content, never live references.

import albedo_sdk/compaction_prompt
import albedo_sdk/http_api as api
import albedo_wire
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Source {
  Source(
    name: String,
    path: String,
    workspace: Option(String),
    id: Option(String),
    revision: Option(Int),
  )
}

pub type PromptSet {
  PromptSet(
    system: Option(String),
    compaction: Option(compaction_prompt.Policy),
    sources: List(Source),
  )
}

pub const metadata_limit = 8192

pub const stored_metadata_limit = 18_432

pub type Metadata {
  Metadata(has_system: Bool, has_compaction: Bool, sources: List(Source))
}

pub fn metadata(value: PromptSet) -> Metadata {
  Metadata(value.system != None, value.compaction != None, value.sources)
}

pub fn validate(value: PromptSet) -> Result(PromptSet, String) {
  use _ <- result.try(check(
    value.system != None || value.compaction != None,
    "provide main or compaction instructions",
  ))
  use _ <- result.try(case value.system {
    None -> Ok(Nil)
    Some(text) -> {
      use _ <- result.try(check(
        string.trim(text) != "",
        "main instructions must not be whitespace-only",
      ))
      check(
        string.code_unit_size(text) <= 1_048_576,
        "main instructions exceed 1048576 UTF-8 bytes",
      )
    }
  })
  use _ <- result.try(case value.compaction {
    None -> Ok(Nil)
    Some(policy) -> compaction_prompt.validate(policy)
  })
  use _ <- result.try(validate_metadata(metadata(value), False))
  use _ <- result.try(check(
    string.code_unit_size(json.to_string(encode(value))) <= api.response_limit,
    "encoded prompts exceed the response budget",
  ))
  Ok(value)
}

fn validate_sources(sources: List(Source)) -> Result(Nil, String) {
  use _ <- result.try(check(
    list.length(sources) <= 32,
    "prompts have more than 32 sources",
  ))
  list.try_each(sources, fn(source) {
    use _ <- result.try(text(source.name, 128))
    use _ <- result.try(text(source.path, 4096))
    use _ <- result.try(optional_text(source.workspace, 4096))
    use _ <- result.try(optional_text(source.id, 64))
    check(
      case source.revision {
        None -> True
        Some(revision) -> revision > 0
      },
      "source revision must be positive",
    )
  })
}

fn optional_text(value: Option(String), limit: Int) -> Result(Nil, String) {
  case value {
    None -> Ok(Nil)
    Some(value) -> text(value, limit)
  }
}

fn text(value: String, limit: Int) -> Result(Nil, String) {
  use _ <- result.try(check(
    string.code_unit_size(value) <= limit,
    "prompt source metadata exceeds its limit",
  ))
  check(no_controls(<<value:utf8>>), "prompt source metadata contains controls")
}

fn no_controls(bytes: BitArray) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> byte >= 32 && byte != 127 && no_controls(rest)
    _ -> True
  }
}

fn check(condition: Bool, reason: String) -> Result(Nil, String) {
  use <- bool.guard(when: condition, return: Ok(Nil))
  Error(reason)
}

pub fn encode(value: PromptSet) -> json.Json {
  json.object([
    #("system", json.nullable(value.system, json.string)),
    #("compaction", json.nullable(value.compaction, compaction_prompt.encode)),
    #("sources", json.array(value.sources, encode_source)),
  ])
}

fn encode_source(source: Source) -> json.Json {
  json.object([
    #("name", json.string(source.name)),
    #("path", json.string(source.path)),
    #("workspace", json.nullable(source.workspace, json.string)),
    #("id", json.nullable(source.id, json.string)),
    #("revision", json.nullable(source.revision, json.int)),
  ])
}

pub fn encode_metadata(value: Metadata) -> json.Json {
  json.object([
    #("has_system", json.bool(value.has_system)),
    #("has_compaction", json.bool(value.has_compaction)),
    #("sources", json.array(value.sources, encode_source)),
  ])
}

pub fn decoder() -> decode.Decoder(PromptSet) {
  use value <- decode.then(
    decode.one_of(object_decoder(), [
      decode.map(decode.string, fn(text) { PromptSet(Some(text), None, []) }),
    ]),
  )
  case validate(value) {
    Ok(value) -> decode.success(value)
    Error(reason) -> decode.failure(value, reason)
  }
}

/// Decode an already-persisted object, including legacy-expanded instructions.
/// Interactive input must use decoder(), which also enforces current budgets.
pub fn stored_decoder() -> decode.Decoder(PromptSet) {
  object_decoder()
}

fn object_decoder() -> decode.Decoder(PromptSet) {
  albedo_wire.closed(["system", "compaction", "sources"], {
    use system <- decode.optional_field(
      "system",
      None,
      decode.optional(decode.string),
    )
    use compaction <- decode.optional_field(
      "compaction",
      None,
      decode.optional(compaction_prompt.decoder()),
    )
    use sources <- decode.optional_field(
      "sources",
      [],
      decode.list(source_decoder()),
    )
    decode.success(PromptSet(system, compaction, sources))
  })
}

fn source_decoder() -> decode.Decoder(Source) {
  albedo_wire.closed(["name", "path", "workspace", "id", "revision"], {
    use name <- decode.field("name", decode.string)
    use path <- decode.field("path", decode.string)
    use workspace <- decode.optional_field(
      "workspace",
      None,
      decode.optional(decode.string),
    )
    use id <- decode.optional_field("id", None, decode.optional(decode.string))
    use revision <- decode.optional_field(
      "revision",
      None,
      decode.optional(decode.int),
    )
    decode.success(Source(name, path, workspace, id, revision))
  })
}

pub fn metadata_decoder() -> decode.Decoder(Metadata) {
  metadata_decoder_with_legacy(False)
}

/// Decode stored summaries, preserving the old single-persona source envelope.
pub fn stored_metadata_decoder() -> decode.Decoder(Metadata) {
  metadata_decoder_with_legacy(True)
}

/// Validate an already-decoded stored summary without re-encoding its envelope.
pub fn validate_stored_metadata(value: Metadata) -> Result(Metadata, String) {
  use _ <- result.try(validate_metadata(value, True))
  Ok(value)
}

fn metadata_decoder_with_legacy(
  allow_legacy_single_source: Bool,
) -> decode.Decoder(Metadata) {
  albedo_wire.closed(["has_system", "has_compaction", "sources"], {
    use has_system <- decode.field("has_system", decode.bool)
    use has_compaction <- decode.field("has_compaction", decode.bool)
    use sources <- decode.optional_field(
      "sources",
      [],
      decode.list(source_decoder()),
    )
    let value = Metadata(has_system, has_compaction, sources)
    case validate_metadata(value, allow_legacy_single_source) {
      Ok(Nil) -> decode.success(value)
      Error(reason) -> decode.failure(value, reason)
    }
  })
}

fn validate_metadata(
  value: Metadata,
  allow_legacy_single_source: Bool,
) -> Result(Nil, String) {
  use _ <- result.try(validate_sources(value.sources))
  let size = string.code_unit_size(json.to_string(encode_metadata(value)))
  let stored_legacy_bound =
    allow_legacy_single_source
    && size <= stored_metadata_limit
    && complete_named_source(value.sources)
  case size <= metadata_limit || stored_legacy_bound {
    True -> Ok(Nil)
    False -> Error("encoded prompt metadata exceeds its byte limit")
  }
}

fn complete_named_source(sources: List(Source)) -> Bool {
  case sources {
    [Source(name, path, Some(_), Some(id), Some(_))] ->
      string.trim(name) != ""
      && string.trim(path) != ""
      && string.trim(id) != ""
    _ -> False
  }
}

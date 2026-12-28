//// Encoded response validation shared by the human service and reload.

import albedo_ext_personas/parser
import albedo_sdk/http_api as api
import albedo_sdk/personas as ledger
import albedo_wire/personas as wire
import gleam/bool
import gleam/json
import gleam/result
import gleam/string

pub fn validate(definition: ledger.Definition) -> Result(Nil, String) {
  let exported = parser.export(definition)
  use _ <- result.try(
    case string.code_unit_size(exported) <= parser.max_file_bytes {
      True -> Ok(Nil)
      False -> Error("exported persona exceeds byte limit")
    },
  )
  use _ <- result.try(budget(ledger.encode(definition)))
  budget(
    wire.encode_persona_export(wire.PersonaExport(
      definition.id <> ".md",
      exported,
    )),
  )
}

pub fn budget(body: json.Json) -> Result(Nil, String) {
  use <- bool.guard(
    when: api.encoded_size(body) <= api.response_limit - 128,
    return: Ok(Nil),
  )
  Error("persona resource exceeds encoded response budget")
}

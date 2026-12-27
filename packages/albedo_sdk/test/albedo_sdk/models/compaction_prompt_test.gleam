import albedo_property
import albedo_sdk/compaction_prompt
import gleam/json
import gleam/string
import qcheck

pub fn valid_policies_round_trip_without_normalizing_text_test() -> Nil {
  let text = qcheck.string_from(qcheck.printable_ascii_codepoint())
  use #(mode, suffix) <- albedo_property.run(
    300,
    qcheck.map2(
      qcheck.from_generators(qcheck.return(compaction_prompt.Augment), [
        qcheck.return(compaction_prompt.ReplaceSystem),
      ]),
      text,
      fn(mode, suffix) { #(mode, suffix) },
    ),
  )
  let instructions = "  Keep this exactly:\n\t\r\u{0000}" <> suffix
  let policy = compaction_prompt.Policy(mode, instructions)
  assert compaction_prompt.validate(policy) == Ok(Nil)
  let encoded = compaction_prompt.encode(policy)
  let assert Ok(decoded) =
    json.parse(json.to_string(encoded), compaction_prompt.decoder())
  assert decoded == policy
  assert string.code_unit_size(decoded.instructions) <= 32_768
}

pub fn instruction_limit_counts_utf8_bytes_test() -> Nil {
  use count <- albedo_property.run(30, qcheck.bounded_int(16_383, 16_385))
  let policy =
    compaction_prompt.Policy(
      compaction_prompt.Augment,
      string.repeat("é", count),
    )
  assert compaction_prompt.validate(policy)
    == case count {
      16_383 | 16_384 -> Ok(Nil)
      _ -> Error("compaction instructions exceed 32768 UTF-8 bytes")
    }
}

pub fn decoder_rejects_malformed_policies_test() -> Nil {
  use #(which, suffix) <- albedo_property.run(
    100,
    qcheck.map2(
      qcheck.bounded_int(0, 3),
      qcheck.string_from(qcheck.printable_ascii_codepoint()),
      fn(which, suffix) { #(which, suffix) },
    ),
  )
  let mode = case which {
    0 -> "unknown_" <> suffix
    _ -> "augment"
  }
  let instructions = case which {
    1 -> string.repeat(" \n\t", string.code_unit_size(suffix) + 1)
    3 -> string.repeat("x", 32_769 + string.code_unit_size(suffix))
    _ -> "valid text"
  }
  let extra = case which {
    2 -> [#("unexpected_" <> suffix, json.null())]
    _ -> []
  }
  let malformed =
    json.object([
      #("mode", json.string(mode)),
      #("instructions", json.string(instructions)),
      ..extra
    ])
  let assert Error(_) =
    json.parse(json.to_string(malformed), compaction_prompt.decoder())
  Nil
}

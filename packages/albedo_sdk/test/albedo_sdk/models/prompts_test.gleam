import albedo_property
import albedo_sdk/compaction_prompt
import albedo_sdk/personas
import albedo_sdk/prompts
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn prompt_values_round_trip_without_changing_content_test() -> Nil {
  use suffix <- albedo_property.run(
    200,
    qcheck.string_from(qcheck.printable_ascii_codepoint()),
  )
  let text = "  private prompt text:\n\t\r\u{0000}é" <> suffix
  let source =
    prompts.Source(
      "Reviewer",
      "/workspace/reviewer.md",
      Some("/workspace"),
      Some("reviewer"),
      Some(3),
    )
  let value =
    prompts.PromptSet(
      Some(text),
      Some(compaction_prompt.Policy(
        compaction_prompt.Augment,
        "Keep findings distinct.",
      )),
      [source],
    )
  let assert Ok(value) = prompts.validate(value)
  let assert Ok(decoded) =
    json.parse(json.to_string(prompts.encode(value)), prompts.decoder())
  assert decoded == value
  let assert Ok(literal) =
    json.parse(json.to_string(json.string(text)), prompts.decoder())
  assert literal == prompts.PromptSet(Some(text), None, [])
  let metadata = prompts.metadata(value)
  let encoded_metadata = json.to_string(prompts.encode_metadata(metadata))
  let assert Ok(decoded_metadata) =
    json.parse(encoded_metadata, prompts.metadata_decoder())
  assert decoded_metadata == metadata
  assert !string.contains(encoded_metadata, "private prompt text:")
  assert !string.contains(encoded_metadata, "Keep findings distinct.")
}

pub fn prompt_decoder_rejects_invalid_values_test() -> Nil {
  use which <- albedo_property.run(80, qcheck.bounded_int(0, 5))
  let value = case which {
    0 -> "{}"
    1 -> "{\"system\":\" \\n\\t\"}"
    2 -> "{\"system\":\"ok\",\"model\":\"not-a-prompt-setting\"}"
    3 ->
      "{\"system\":\"ok\",\"compaction\":{\"mode\":\"unknown\",\"instructions\":\"x\"}}"
    4 -> "{\"system\":7}"
    _ ->
      "{\"system\":\"ok\",\"sources\":[{\"name\":\"source\",\"path\":\"/file\",\"revision\":0}]}"
  }
  let assert Error(_) = json.parse(value, prompts.decoder())
  Nil
}

pub fn compaction_only_values_and_source_bounds_are_independent_test() -> Nil {
  use count <- albedo_property.run(60, qcheck.bounded_int(31, 33))
  let source = prompts.Source("file", "/file.md", None, None, None)
  let value =
    prompts.PromptSet(
      None,
      Some(compaction_prompt.Policy(
        compaction_prompt.ReplaceSystem,
        "Summarize precisely.",
      )),
      list.repeat(source, count),
    )
  case count <= 32 {
    True -> {
      let assert Ok(decoded) =
        json.parse(json.to_string(prompts.encode(value)), prompts.decoder())
      assert decoded == value
      assert prompts.metadata(value).has_system == False
      assert prompts.metadata(value).has_compaction == True
    }
    False -> {
      let assert Error(_) = prompts.validate(value)
      Nil
    }
  }
}

pub fn prompt_metadata_budget_rejects_oversized_sources_test() -> Nil {
  use path_size <- albedo_property.run(60, qcheck.bounded_int(1800, 4095))
  let source =
    prompts.Source(
      "source",
      "/" <> string.repeat("p", path_size),
      None,
      None,
      None,
    )
  let value = prompts.PromptSet(Some("keep this"), None, list.repeat(source, 5))
  let assert Error(_) = prompts.validate(value)
  Nil
}

pub fn prompt_metadata_budget_accepts_bounded_sources_test() -> Nil {
  use #(count, path_size) <- albedo_property.run(
    80,
    qcheck.tuple2(qcheck.bounded_int(0, 32), qcheck.bounded_int(1, 128)),
  )
  let source =
    prompts.Source(
      "source",
      "/" <> string.repeat("p", path_size),
      None,
      None,
      None,
    )
  let value =
    prompts.PromptSet(Some("keep this"), None, list.repeat(source, count))
  let assert Ok(valid) = prompts.validate(value)
  let metadata = prompts.metadata(valid)
  let encoded = json.to_string(prompts.encode_metadata(metadata))
  assert string.code_unit_size(encoded) <= prompts.metadata_limit
}

pub fn metadata_decoder_rejects_overwide_new_summaries_test() -> Nil {
  use path_size <- albedo_property.run(40, qcheck.bounded_int(1800, 4095))
  let source =
    prompts.Source(
      "source",
      "/" <> string.repeat("p", path_size),
      None,
      None,
      None,
    )
  let value = prompts.Metadata(True, False, list.repeat(source, 5))
  let encoded = json.to_string(prompts.encode_metadata(value))
  let assert True = string.code_unit_size(encoded) > prompts.metadata_limit
  let assert Error(_) = json.parse(encoded, prompts.metadata_decoder())
  Nil
}

pub fn stored_metadata_decoder_accepts_maximum_legacy_source_test() -> Nil {
  use #(name_choice, path_choice, workspace_choice, id_choice) <- albedo_property.run(
    40,
    qcheck.tuple4(
      qcheck.bounded_int(0, 1),
      qcheck.bounded_int(0, 1),
      qcheck.bounded_int(0, 1),
      qcheck.bounded_int(0, 1),
    ),
  )
  let escaped = fn(choice) {
    case choice {
      0 -> "\""
      _ -> "\\"
    }
  }
  let source =
    prompts.Source(
      string.repeat(escaped(name_choice), 128),
      string.repeat(escaped(path_choice), 4096),
      Some(string.repeat(escaped(workspace_choice), 4096)),
      Some(string.repeat(escaped(id_choice), 64)),
      Some(1),
    )
  let value = prompts.Metadata(True, False, [source])
  let encoded = json.to_string(prompts.encode_metadata(value))
  let size = string.code_unit_size(encoded)
  let assert True = size > prompts.metadata_limit
  let assert True = size <= prompts.stored_metadata_limit
  let assert Error(_) = json.parse(encoded, prompts.metadata_decoder())
  let assert Ok(decoded) =
    json.parse(encoded, prompts.stored_metadata_decoder())
  assert decoded == value
}

pub fn stored_metadata_value_validation_rejects_overlong_source_fields_test() -> Nil {
  use path_size <- albedo_property.run(40, qcheck.bounded_int(4097, 5000))
  let value =
    prompts.Metadata(True, False, [
      prompts.Source(
        "legacy",
        string.repeat("p", path_size),
        Some("/workspace"),
        Some("legacy-id"),
        Some(1),
      ),
    ])
  let assert Error(_) = prompts.validate_stored_metadata(value)
  Nil
}

pub fn stored_metadata_decoder_rejects_overwide_multiple_sources_test() -> Nil {
  use count <- albedo_property.run(40, qcheck.bounded_int(2, 32))
  let source =
    prompts.Source(
      "source",
      "/" <> string.repeat("p", 4095),
      Some("/workspace"),
      Some("source-id"),
      Some(1),
    )
  let value = prompts.Metadata(True, False, list.repeat(source, count))
  let encoded = json.to_string(prompts.encode_metadata(value))
  let assert True = string.code_unit_size(encoded) > prompts.metadata_limit
  let assert Error(_) = json.parse(encoded, prompts.stored_metadata_decoder())
  Nil
}

pub fn stored_metadata_rejects_incomplete_legacy_source_test() -> Nil {
  use choice <- albedo_property.run(20, qcheck.bounded_int(0, 1))
  let escaped = case choice {
    0 -> "\""
    _ -> "\\"
  }
  let source =
    prompts.Source(
      "legacy",
      "/" <> string.repeat(escaped, 4095),
      Some("/" <> string.repeat(escaped, 4095)),
      Some("legacy-id"),
      Some(1),
    )
  list.each(
    [
      prompts.Source(..source, name: " "),
      prompts.Source(..source, path: ""),
      prompts.Source(..source, workspace: None),
      prompts.Source(..source, id: None),
      prompts.Source(..source, id: Some(" ")),
      prompts.Source(..source, revision: None),
    ],
    fn(incomplete) {
      let metadata = prompts.Metadata(True, False, [incomplete])
      let encoded = json.to_string(prompts.encode_metadata(metadata))
      let assert True = string.code_unit_size(encoded) > prompts.metadata_limit
      let assert Error(_) =
        json.parse(encoded, prompts.stored_metadata_decoder())
      Nil
    },
  )
}

pub fn prompt_limits_reject_utf8_and_encoded_overflow_test() -> Nil {
  use which <- albedo_property.run(40, qcheck.bounded_int(0, 2))
  let text = case which {
    0 -> string.repeat("é", 524_289)
    1 -> string.repeat("\u{0000}", 180_000)
    _ -> "ok"
  }
  let source =
    prompts.Source(string.repeat("s", 129), "/file", None, None, None)
  let sources = case which {
    2 -> [source]
    _ -> []
  }
  let assert Error(_) =
    prompts.validate(prompts.PromptSet(Some(text), None, sources))
  Nil
}

pub fn stored_legacy_wrappers_do_not_take_new_input_budget_test() -> Nil {
  use reserve <- albedo_property.run(8, qcheck.bounded_int(0, 8))
  let empty =
    personas.Definition(
      "old",
      1,
      "Old",
      "",
      "",
      None,
      None,
      "/old.md",
      "",
      "",
      [],
      False,
      None,
    )
  let overhead = string.code_unit_size(json.to_string(personas.encode(empty)))
  let body = string.repeat("x", 1_048_576 - overhead - reserve)
  let old = personas.Definition(..empty, instructions: body, body: body)
  assert string.code_unit_size(json.to_string(personas.encode(old)))
    <= 1_048_576
  let loaded = personas.to_prompts(old)
  let value =
    prompts.PromptSet(
      ..loaded,
      system: Some(
        "\nYour selected persona is Old. Follow this persona's identity and behavior instead of conflicting identity preferences in workspace conventions; keep the project's technical and workflow conventions.\n\n"
        <> body,
      ),
    )
  let encoded = json.to_string(prompts.encode(value))
  let stored_matches = case json.parse(encoded, prompts.stored_decoder()) {
    Ok(decoded) -> decoded == value
    Error(_) -> False
  }
  assert stored_matches
  let assert Error(_) = prompts.validate(value)
  Nil
}

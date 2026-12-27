//// Failsafe YAML parsing preserves duplicate keys, keeps scalars as strings,
//// and rejects anchors, aliases, unrecognized tags, and multi-document streams.

import albedo_property
import albedo_sdk/yaml
import gleam/json
import gleam/list
import gleam/string
import qcheck

pub fn parses_mappings_sequences_and_duplicate_keys_test() -> Nil {
  let assert Ok(yaml.Items([
    yaml.Pair(yaml.Text("name"), yaml.Text("Rune")),
    yaml.Pair(yaml.Text("name"), yaml.Text("Second")),
    yaml.Pair(yaml.Text("includes"), yaml.Items([yaml.Text("a.md")])),
    yaml.Pair(yaml.Text("compaction"), yaml.Text("null")),
  ])) =
    yaml.parse_document(
      "name: Rune\nname: Second\nincludes:\n  - a.md\ncompaction: null\n",
    )
  Nil
}

pub fn rejects_anchors_aliases_and_bad_yaml_test() -> Nil {
  assert yaml.parse_document("name: &a Rune\n")
    == Error(yaml.AnchorsUnsupported)
  assert yaml.parse_document("name: *a\n") == Error(yaml.AliasesUnsupported)
  assert yaml.parse_document("a: !custom value\n") == Error(yaml.Invalid)
  assert yaml.parse_document("---\na: 1\n---\nb: 2\n") == Error(yaml.Invalid)
  assert yaml.parse_document("a: [unclosed\n") == Error(yaml.Invalid)
}

pub fn roundtrips_json_quoted_scalars_without_crashing_test() -> Nil {
  use value <- albedo_property.run(100, qcheck.string())
  let doc = "text: " <> json.to_string(json.string(value)) <> "\n"
  assert yaml.parse_document(doc)
    == Ok(yaml.Items([yaml.Pair(yaml.Text("text"), yaml.Text(value))]))
    as string.inspect(value)
}

pub fn arbitrary_inputs_never_crash_test() -> Nil {
  use input <- albedo_property.run(
    100,
    qcheck.from_generators(qcheck.string(), [
      qcheck.string_from(
        qcheck.codepoint_from_strings("&", [
          "*",
          "!",
          ":",
          "\n",
          "[",
          "]",
          "-",
          " ",
        ]),
      ),
    ]),
  )
  let _ = yaml.parse_document(input)
  let _ = list.length([input])
  Nil
}

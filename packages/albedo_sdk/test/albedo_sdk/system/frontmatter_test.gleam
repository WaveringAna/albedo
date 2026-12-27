import albedo_property
import albedo_sdk/skills/frontmatter
import albedo_sdk/yaml
import gleam/bit_array
import gleam/string
import qcheck

pub fn yaml_reject_anchors_and_aliases_test() -> Nil {
  assert yaml.reject_anchors_and_aliases("name: &anchor demo\ndescription: ok")
    == Error(yaml.AnchorsUnsupported)
  assert yaml.reject_anchors_and_aliases("name: demo\ndescription: *alias")
    == Error(yaml.AliasesUnsupported)
  assert yaml.reject_anchors_and_aliases("name: demo\ndescription: plain text")
    == Ok(Nil)
}

pub fn frontmatter_diagnostics_test() -> Nil {
  let anchor_doc = <<"---\nname: &x demo\ndescription: ok\n---\nbody":utf8>>
  assert frontmatter.parse(anchor_doc, "demo")
    == Error("YAML anchors are not supported")

  let alias_doc = <<"---\nname: demo\ndescription: *x\n---\nbody":utf8>>
  assert frontmatter.parse(alias_doc, "demo")
    == Error("YAML aliases are not supported")

  let invalid_tag_doc = <<"---\ndescription: !unknown text\n---\n":utf8>>
  assert frontmatter.parse(invalid_tag_doc, "fallback")
    == Error("invalid YAML frontmatter")

  let empty_doc = <<"---\n\n---\nbody":utf8>>
  assert frontmatter.parse(empty_doc, "fallback")
    == Error("frontmatter must contain one YAML mapping")

  let list_doc = <<"---\n- name\n- description\n---\n":utf8>>
  assert frontmatter.parse(list_doc, "fallback")
    == Error("frontmatter must be a YAML mapping")

  let missing_desc_dup_name = <<"---\nname: demo\nname: other\n---\n":utf8>>
  assert frontmatter.parse(missing_desc_dup_name, "fallback")
    == Error("frontmatter is missing description")

  let dup_name_doc = <<
    "---\nname: demo\nname: demo\ndescription: text\n---\n":utf8,
  >>
  assert frontmatter.parse(dup_name_doc, "fallback")
    == Error("frontmatter has duplicate name or description fields")

  let nested_chardata_doc = <<"---\ndescription: [[hello], world]\n---\n":utf8>>
  assert frontmatter.parse(nested_chardata_doc, "fallback")
    == Ok(#("fallback", "helloworld"))
}

pub fn frontmatter_binary_body_and_invalid_yaml_utf8_test() -> Nil {
  let valid_header_binary_body =
    bit_array.concat([
      <<"---\nname: valid-name\ndescription: valid desc\n---\n":utf8>>,
      <<0xff, 0xfe, 0x80, 0x00>>,
    ])
  assert frontmatter.parse(valid_header_binary_body, "valid-name")
    == Ok(#("valid-name", "valid desc"))

  let invalid_yaml_utf8 =
    bit_array.concat([
      <<"---\nname: valid-name\ndescription: ":utf8>>,
      <<0xff, 0xfe>>,
      <<"\n---\nbody":utf8>>,
    ])
  assert frontmatter.parse(invalid_yaml_utf8, "valid-name")
    == Error("frontmatter strings must be valid UTF-8")
}

pub fn frontmatter_anchor_alias_property_test() -> Nil {
  let token_char = qcheck.bounded_int(97, 122)
  let ident =
    qcheck.list_from(token_char)
    |> qcheck.map(fn(codes: List(Int)) -> String {
      "k" <> string.slice(list_to_ascii(codes), 0, 12)
    })
  let sigil = qcheck.from_generators(qcheck.return("&"), [qcheck.return("*")])
  let inject_in_name = qcheck.bool()
  let byte_gen =
    qcheck.list_from(qcheck.bounded_int(0, 255))
    |> qcheck.map(bit_array_from_bytes)
  let generator =
    qcheck.map4(
      sigil,
      ident,
      inject_in_name,
      byte_gen,
      fn(marker: String, label: String, in_name: Bool, body_bytes: BitArray) -> #(
        String,
        String,
        Bool,
        BitArray,
      ) {
        #(marker, label, in_name, body_bytes)
      },
    )

  albedo_property.run(
    80,
    generator,
    fn(sample: #(String, String, Bool, BitArray)) -> Nil {
      let #(marker, label, in_name, body_bytes) = sample
      let node_expr = case marker {
        "&" -> "&" <> label <> " ok"
        _ -> "*" <> label
      }
      let yaml_block = case in_name {
        True -> "---\nname: " <> node_expr <> "\ndescription: ok\n---\n"
        False -> "---\nname: ok\ndescription: " <> node_expr <> "\n---\n"
      }
      let bytes =
        bit_array.concat([bit_array.from_string(yaml_block), body_bytes])
      let expected = case marker {
        "&" -> Error("YAML anchors are not supported")
        _ -> Error("YAML aliases are not supported")
      }
      assert frontmatter.parse(bytes, "ok") == expected
    },
  )
}

fn list_to_ascii(codes: List(Int)) -> String {
  codes
  |> string_from_ascii_bytes(<<>>)
}

fn string_from_ascii_bytes(codes: List(Int), acc: BitArray) -> String {
  case codes {
    [] ->
      case bit_array.to_string(acc) {
        Ok(text) -> text
        Error(Nil) -> ""
      }
    [code, ..rest] -> string_from_ascii_bytes(rest, <<acc:bits, code:8>>)
  }
}

fn bit_array_from_bytes(codes: List(Int)) -> BitArray {
  pack_bytes(codes, <<>>)
}

fn pack_bytes(codes: List(Int), acc: BitArray) -> BitArray {
  case codes {
    [] -> acc
    [code, ..rest] -> pack_bytes(rest, <<acc:bits, code:8>>)
  }
}

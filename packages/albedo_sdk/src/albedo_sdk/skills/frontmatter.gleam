//// Skill metadata policy: bounded frontmatter extraction, failsafe YAML
//// parsing via `sdk/yaml`, and the name and description rules.

import albedo_bytes/scalars
import albedo_file
import albedo_sdk/yaml
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_frontmatter_bytes = 65_536

/// Read one resolved instruction file, using the installed directory when name
/// is absent. Both discovery and selected-skill revalidation use this policy.
pub fn read(
  path: String,
  directory_name: String,
) -> Result(#(String, String, List(String)), String) {
  use bytes <- result.try(
    albedo_file.read_prefix(path, max_frontmatter_bytes + 1)
    |> result.replace_error("SKILL.md cannot be read"),
  )
  details(bytes, directory_name)
}

/// Parse an already bounded prefix. The body need not be UTF-8, and is never
/// passed to the YAML parser.
pub fn parse(
  bytes: BitArray,
  directory_name: String,
) -> Result(#(String, String), String) {
  details(bytes, directory_name)
  |> result.map(fn(found) { #(found.0, found.1) })
}

/// Every top-level field of a `SKILL.md`'s frontmatter, in order, as the
/// failsafe YAML parser reads it: a skill served over MCP is checked field by
/// field against the frontmatter its server lists (SEP-2640).
pub fn fields(bytes: BitArray) -> Result(List(#(String, yaml.Node)), String) {
  use raw_yaml <- result.try(extract(bytes))
  use yaml_text <- result.try(
    bit_array.to_string(raw_yaml)
    |> result.replace_error("frontmatter strings must be valid UTF-8"),
  )
  case yaml.parse_document(yaml_text) {
    Ok(yaml.Items(document)) ->
      list.try_map(document, fn(node) {
        case node {
          yaml.Pair(yaml.Text(key), value) -> Ok(#(key, value))
          _ -> Error("frontmatter must be a YAML mapping of named fields")
        }
      })
    Ok(_) -> Error("frontmatter must be a YAML mapping")
    Error(_) -> Error("invalid YAML frontmatter")
  }
}

fn details(
  bytes: BitArray,
  directory_name: String,
) -> Result(#(String, String, List(String)), String) {
  use raw_yaml <- result.try(extract(bytes))
  use yaml_text <- result.try(
    bit_array.to_string(raw_yaml)
    |> result.replace_error("frontmatter strings must be valid UTF-8"),
  )
  case yaml.parse_document(yaml_text) {
    Ok(yaml.Items(document)) -> metadata(document, directory_name)
    Ok(_) -> Error("frontmatter must be a YAML mapping")
    Error(yaml.AnchorsUnsupported) -> Error("YAML anchors are not supported")
    Error(yaml.AliasesUnsupported) -> Error("YAML aliases are not supported")
    Error(yaml.Invalid) ->
      case string.trim(yaml_text) == "" {
        True -> Error("frontmatter must contain one YAML mapping")
        False -> Error("invalid YAML frontmatter")
      }
  }
}

fn extract(bytes: BitArray) -> Result(BitArray, String) {
  case bytes {
    <<>> -> Error("empty SKILL.md")
    _ -> {
      let #(first, rest) = line(bytes, bytes, 0)
      case delimiter(first) {
        True -> find_end(rest, [], bit_array.byte_size(first) + 1)
        False -> Error("SKILL.md must begin with YAML frontmatter")
      }
    }
  }
}

// Slice the original binary rather than copying a line one byte at a time.
fn line(
  original: BitArray,
  remaining: BitArray,
  size: Int,
) -> #(BitArray, BitArray) {
  case remaining {
    <<10, rest:bytes>> ->
      case original {
        <<prefix:bytes-size(size), _:bytes>> -> #(prefix, rest)
        _ -> #(original, rest)
      }
    <<_, rest:bytes>> -> line(original, rest, size + 1)
    _ -> #(original, <<>>)
  }
}

fn delimiter(line: BitArray) -> Bool {
  line == <<"---":utf8>> || line == <<"---\r":utf8>>
}

fn find_end(
  remaining: BitArray,
  lines: List(BitArray),
  bytes: Int,
) -> Result(BitArray, String) {
  // binary:split includes a final empty line, which also counts its newline
  // in the original boundary check. Preserve that diagnostic at the limit.
  let #(next, rest) = line(remaining, remaining, 0)
  let total = bytes + bit_array.byte_size(next) + 1
  case total > max_frontmatter_bytes, delimiter(next), remaining {
    True, _, _ -> Error("YAML frontmatter exceeds 65536 bytes")
    False, True, _ -> Ok(lines |> list.reverse |> bit_array.concat)
    False, False, <<>> ->
      Error("YAML frontmatter is not closed within 65536 bytes")
    False, False, _ -> {
      let separator = case lines {
        [] -> <<>>
        _ -> <<10>>
      }
      find_end(rest, [next, separator, ..lines], total)
    }
  }
}

fn metadata(
  document: List(yaml.Node),
  directory_name: String,
) -> Result(#(String, String, List(String)), String) {
  use fields <- result.try(
    list.try_map(document, fn(node) {
      case node {
        yaml.Pair(key, value) -> Ok(#(key, value))
        _ -> Error("frontmatter must be a YAML mapping")
      }
    }),
  )
  use requirements <- result.try(case values(fields, "albedo-requires") {
    [] -> Ok([])
    [yaml.Text(text)] ->
      Ok(string.split(text, " ") |> list.filter(fn(item) { item != "" }))
    _ -> Error("albedo-requires must be a space-separated string")
  })
  let names = values(fields, "name")
  let descriptions = values(fields, "description")
  use #(name, description) <- result.try(case names, descriptions {
    [name], [description] -> validate(Some(name), description)
    _, [] -> Error("frontmatter is missing description")
    [], [description] -> validate(None, description)
    _, _ -> Error("frontmatter has duplicate name or description fields")
  })
  case name {
    Some(name) -> Ok(#(name, description, requirements))
    None ->
      case valid_name(directory_name) {
        True -> Ok(#(directory_name, description, requirements))
        False -> Error("directory name is not a valid skill name")
      }
  }
}

fn values(
  fields: List(#(yaml.Node, yaml.Node)),
  name: String,
) -> List(yaml.Node) {
  let key = yaml.Text(name)
  fields
  |> list.filter(fn(field) { field.0 == key })
  |> list.map(fn(field) { field.1 })
}

fn validate(
  name: Option(yaml.Node),
  description: yaml.Node,
) -> Result(#(Option(String), String), String) {
  use name <- result.try(case name {
    None -> Ok(None)
    Some(value) -> scalar_text(value) |> result.map(Some)
  })
  use description <- result.try(scalar_text(description))
  let description = string.trim(description)
  let name_valid = case name {
    None -> True
    Some(value) -> valid_name(value)
  }
  case name_valid, description != "" && scalars.length(description) <= 1024 {
    True, True -> Ok(#(name, description))
    False, _ -> Error("frontmatter name is invalid")
    _, False -> Error("frontmatter description is invalid")
  }
}

// Preserve yamerl's chardata compatibility, including nested string lists.
fn scalar_text(node: yaml.Node) -> Result(String, String) {
  case node {
    yaml.Text(text) -> Ok(text)
    yaml.Items(items) ->
      list.try_map(items, scalar_text) |> result.map(string.concat)
    yaml.Pair(_, _) | yaml.Null | yaml.Other ->
      Error("name and description must be YAML strings")
  }
}

fn valid_name(name: String) -> Bool {
  string.code_unit_size(name) >= 1
  && string.code_unit_size(name) <= 64
  && name_characters(<<name:utf8>>, False)
}

fn name_characters(bytes: BitArray, after_alphanumeric: Bool) -> Bool {
  case bytes {
    <<>> -> after_alphanumeric
    // Preserve the old regex's `$` anchor, which accepts a terminal LF.
    <<10>> -> after_alphanumeric
    <<45, rest:bytes>> if after_alphanumeric -> name_characters(rest, False)
    <<char, rest:bytes>>
      if char >= 97 && char <= 122 || char >= 48 && char <= 57
    -> name_characters(rest, True)
    _ -> False
  }
}

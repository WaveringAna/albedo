//// Settings in `$ALBEDO_HOME/extensions.json`, one section per extension
//// and one per part of the daemon that declares its own. Each declares the
//// settings it reads (`Section`), so the daemon can list, check and save
//// them; `load` reads a section nothing declares. Credentials never appear
//// in decoder diagnostics.

import albedo_env
import albedo_file
import albedo_file/info as file_info
import albedo_json
import albedo_sdk/credential_store
import albedo_sdk/settings_documents
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The longest text setting, in bytes.
const text_limit = 4096

/// The most entries a map setting holds.
const map_entries = 64

/// The longest name in a map setting, in bytes.
const map_key_limit = 64

/// One setting as a person sees it: the key it is saved under in its
/// section, a label, what it does, and what it accepts.
pub type Field {
  Field(key: String, label: String, description: String, kind: Kind)
}

/// What a setting accepts. A `None` default means leaving it unset has a
/// meaning of its own, which the description gives.
pub type Kind {
  /// A public value read from the owner when the pane opens.
  Info(read: fn() -> String)
  /// A whole number from `minimum` to `maximum`.
  Whole(default: Option(Int), minimum: Int, maximum: Int)
  /// A boolean with an explicit default.
  Toggle(default: Bool)
  /// Text that is not blank, at most `text_limit` bytes.
  Text(default: Option(String))
  /// A whole number from `minimum` to `maximum`, or `no_limit`.
  Capped(default: Limit, minimum: Int, maximum: Int)
  /// Names to text, at most `map_entries` of them; unset is empty. A name
  /// holds no whitespace or `=`, a value is text, neither holds control
  /// characters.
  Pairs
  /// Each of `rows()` to one of `fixed` or a name in the section's `from`
  /// map, keyed like `Pairs`; an unset row is left out.
  Choices(rows: fn() -> List(Row), fixed: List(String), from: String)
}

/// A row of a `Choices` setting, and what leaving it unset means.
pub type Row {
  Row(name: String, unset: String)
}

/// A cap on how many of something, or none at all.
pub type Limit {
  Limited(Int)
  Unlimited
}

/// What a `Capped` setting is saved as when it has no cap.
const no_limit = -1

/// A declared setting, typed: the decoder its owner reads it with and the
/// field it declares come from one value, so they cannot disagree.
pub opaque type Setting(a) {
  Setting(field: Field, decoder: decode.Decoder(a), default: a)
}

/// Declare an integer with a default and inclusive validation bounds.
/// Use the same value for `field` and `value` so schema and decoding agree.
pub fn whole(
  key: String,
  label: String,
  description: String,
  default: Int,
  minimum: Int,
  maximum: Int,
) -> Setting(Int) {
  Setting(
    Field(key, label, description, Whole(Some(default), minimum, maximum)),
    decode.int,
    default,
  )
}

/// A boolean with an explicit default.
pub fn toggle(
  key: String,
  label: String,
  description: String,
  default: Bool,
) -> Setting(Bool) {
  Setting(Field(key, label, description, Toggle(default)), decode.bool, default)
}

/// A whole number from `minimum` to `maximum`, or `no_limit` for no cap.
pub fn limit(
  key: String,
  label: String,
  description: String,
  default: Limit,
  minimum: Int,
  maximum: Int,
) -> Setting(Limit) {
  Setting(
    Field(key, label, description, Capped(default, minimum, maximum)),
    decode.map(decode.int, fn(number) {
      case number == no_limit {
        True -> Unlimited
        False -> Limited(number)
      }
    }),
    default,
  )
}

/// A whole number that may stay unset.
pub fn optional_whole(
  key: String,
  label: String,
  description: String,
  minimum: Int,
  maximum: Int,
) -> Setting(Option(Int)) {
  Setting(
    Field(key, label, description, Whole(None, minimum, maximum)),
    decode.map(decode.int, Some),
    None,
  )
}

/// Declare nonblank text with a default, limited to `text_limit` bytes.
/// Validation occurs when the section is checked or loaded.
pub fn text(
  key: String,
  label: String,
  description: String,
  default: String,
) -> Setting(String) {
  Setting(
    Field(key, label, description, Text(Some(default))),
    decode.string,
    default,
  )
}

/// Text that may stay unset.
pub fn optional_text(
  key: String,
  label: String,
  description: String,
) -> Setting(Option(String)) {
  Setting(
    Field(key, label, description, Text(None)),
    decode.map(decode.string, Some),
    None,
  )
}

/// Names to text that may stay unset, which reads as empty.
pub fn map(
  key: String,
  label: String,
  description: String,
) -> Setting(Dict(String, String)) {
  Setting(
    Field(key, label, description, Pairs),
    decode.dict(decode.string, decode.string),
    dict.new(),
  )
}

/// Rows to choices that may stay unset, which reads as empty.
pub fn choices(
  key: String,
  label: String,
  description: String,
  rows: fn() -> List(Row),
  fixed: List(String),
  from: Setting(Dict(String, String)),
) -> Setting(Dict(String, String)) {
  Setting(
    Field(key, label, description, Choices(rows, fixed, from.field.key)),
    decode.dict(decode.string, decode.string),
    dict.new(),
  )
}

/// Get the schema field of a typed setting for a section declaration.
pub fn field(setting: Setting(a)) -> Field {
  setting.field
}

/// Decodes `setting` from the section: its default when the key is absent
/// or null. `load_section` has checked the value against the field first.
pub fn value(
  setting: Setting(a),
  next: fn(a) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  decode.optional_field(
    setting.field.key,
    setting.default,
    decode.optional(setting.decoder)
      |> decode.map(option.unwrap(_, setting.default)),
    next,
  )
}

/// The part of `/config` a section belongs to. Every section names one, so
/// settings group by what they configure rather than by who declares them.
pub type Category {
  /// What `web_search` asks and where it asks it.
  WebSearch
  /// How a session's context is kept within its window.
  Context
  /// The agents a session spawns: how many and how deep.
  Agents
  /// The model catalog and keeping prompt caches warm.
  ModelsAndCaching
  /// What the agent drives or reaches: MCP servers, remote kernels, the
  /// desktop.
  Tools
}

/// `category` as the `extension_settings` group reports it.
pub fn category_name(category: Category) -> String {
  case category {
    WebSearch -> "web_search"
    Context -> "context"
    Agents -> "agents"
    ModelsAndCaching -> "models_and_caching"
    Tools -> "tools"
  }
}

/// A whole section: the name it is saved under, a label that says what it
/// configures to someone who does not know who declares it, the category it
/// belongs to, the fields it declares, the decoder that reads them into its
/// owner's config, and the rules across fields that no one field states
/// (`check`).
pub opaque type Section(a) {
  Section(
    name: String,
    label: String,
    category: Category,
    fields: List(Field),
    decoder: decode.Decoder(a),
    check: fn(a) -> Result(a, String),
  )
}

/// Describe one settings section with its schema, decoder, and cross-field
/// check. Construction does no I/O. `check` returns the accepted configuration
/// or a diagnostic that must not contain secrets.
pub fn section(
  name: String,
  label: String,
  category: Category,
  fields: List(Field),
  decoder: decode.Decoder(a),
  check: fn(a) -> Result(a, String),
) -> Section(a) {
  Section(name, label, category, fields, decoder, check)
}

/// A section without its config type, as an extension plugs it in: `accept`
/// answers whether a saved section is one the extension can use.
pub type Declaration {
  Declaration(
    section: String,
    label: String,
    category: Category,
    fields: List(Field),
    accept: fn(Dynamic) -> Result(Nil, String),
  )
}

/// Erase a section's configuration type for `SettingsPlugin`, retaining its
/// schema and validation callback. This does not load persisted values.
pub fn declaration(section: Section(a)) -> Declaration {
  Declaration(
    section.name,
    section.label,
    section.category,
    section.fields,
    fn(value) { parse(section, value) |> result.replace(Nil) },
  )
}

/// Whether `declaration`'s defaults are values its own fields accept, and
/// together a section its own check accepts.
pub fn sound(declaration: Declaration) -> Result(Nil, String) {
  let defaults =
    list.filter_map(declaration.fields, fn(field) {
      case field.kind {
        Whole(Some(default), _, _) -> Ok(#(field.key, dynamic.int(default)))
        Toggle(default) -> Ok(#(field.key, dynamic.bool(default)))
        Text(Some(default)) -> Ok(#(field.key, dynamic.string(default)))
        Capped(default, _, _) ->
          Ok(#(field.key, dynamic.int(limit_value(default))))
        _ -> Error(Nil)
      }
    })
    |> dict.from_list
  use _ <- result.try(
    list.try_each(declaration.fields, fn(field) {
      check_field(declaration.section, field, defaults)
    }),
  )
  declaration.accept(dynamic.properties([]))
}

/// The owner's config from its saved section. A missing section reads as an
/// empty one, so every setting takes its default.
pub fn load_section(section: Section(a)) -> Result(a, String) {
  use sections <- result.try(sections(home()))
  parse_section(sections, section)
}

/// Decode a declared section from an existing settings snapshot.
pub fn parse_section(
  sections: Dict(String, Dynamic),
  section: Section(a),
) -> Result(a, String) {
  parse(
    section,
    dict.get(sections, section.name) |> result.unwrap(dynamic.properties([])),
  )
}

/// An explicit edit to one saved section. Omitted keys remain untouched.
pub type Edit {
  Set(key: String, value: json.Json)
  Remove(key: String)
}

/// Atomically read, change, validate and save one extensions.json section.
/// Missing settings use the section's defaults. Invalid existing settings or
/// callback errors leave the document unchanged. Encoded fields overlay the
/// saved section; Remove deletes a key. Omitted fields, including unknown keys,
/// survive. Setting and removing the same key in one update is refused.
///
/// Both callbacks run under the settings lock. They must be pure and bounded,
/// must not perform settings I/O, and must not include secrets in errors.
/// The returned value is decoded and checked from the final saved candidate.
pub fn update(
  section: Section(a),
  encode: fn(a) -> List(Edit),
  change: fn(a) -> Result(a, String),
) -> Result(a, String) {
  update_section(
    home(),
    section.name,
    fn(saved) {
      use current <- result.try(parse(section, saved))
      use changed <- result.try(change(current))
      let edits = encode(changed)
      let fields =
        list.filter_map(edits, fn(edit) {
          case edit {
            Set(key, value) -> Ok(#(key, value))
            Remove(_) -> Error(Nil)
          }
        })
      let removed =
        list.filter_map(edits, fn(edit) {
          case edit {
            Remove(key) -> Ok(key)
            Set(_, _) -> Error(Nil)
          }
        })
      Ok(#(fields |> json.object |> json.to_string, removed))
    },
    fn(candidate) { parse(section, candidate) },
  )
}

/// The largest extensions.json, in bytes.
const max_bytes = 1_048_576

/// Typed callbacks stay with the section. Only the encoded owned fields cross
/// back into the document, so keys unknown to the section's decoder survive.
fn update_section(
  home: String,
  name: String,
  prepare: fn(Dynamic) -> Result(#(String, List(String)), String),
  validate: fn(Dynamic) -> Result(a, String),
) -> Result(a, String) {
  use <- settings_store.with_lock(home)
  use <- settings_store.guarded
  use bytes <- result.try(read_locked(home))
  use sections <- result.try(json_object(
    bytes,
    "extensions.json must contain a JSON object",
  ))
  let saved = settings_store.object(name, sections)
  use #(encoded, removed) <- result.try(
    prepare(settings_store.to_dynamic(saved)),
  )
  use fields <- result.try(json_object(
    <<encoded:utf8>>,
    "invalid settings in section " <> name,
  ))
  case list.all(removed, fn(key) { !dict.has_key(fields, key) }) {
    False -> Error("cannot set and remove the same key in section " <> name)
    True -> {
      let candidate = dict.merge(dict.drop(saved, removed), fields)
      use value <- result.try(validate(settings_store.to_dynamic(candidate)))
      let updated =
        dict.insert(sections, name, settings_store.to_dynamic(candidate))
      case
        string.code_unit_size(
          albedo_json.encode(settings_store.to_dynamic(updated)),
        )
        <= max_bytes
      {
        False -> Error("extensions.json exceeds 1 MiB")
        True -> {
          settings_store.commit_group(
            home,
            dict.from_list([
              #("extensions.json", settings_store.to_dynamic(updated)),
            ]),
          )
          Ok(value)
        }
      }
    }
  }
}

/// A decoded JSON object.
fn json_object(
  bytes: BitArray,
  invalid: String,
) -> Result(Dict(String, Dynamic), String) {
  json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(invalid)
}

/// `section`'s config from a saved value, checked as `load_section` checks
/// it. Pure, so an owner's policy over its config can be tested without a
/// settings file.
pub fn parse(section: Section(a), value: Dynamic) -> Result(a, String) {
  use values <- result.try(
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(section.name <> " settings must be an object"),
  )
  use _ <- result.try(
    list.try_each(section.fields, fn(field) {
      check_field(section.name, field, values)
    }),
  )
  use config <- result.try(
    decode.run(value, section.decoder)
    |> result.replace_error("invalid settings in section " <> section.name),
  )
  section.check(config)
}

/// Whether the saved value of `field`, if any, is one it accepts. Null
/// counts as unset.
fn check_field(
  section: String,
  field: Field,
  values: Dict(String, Dynamic),
) -> Result(Nil, String) {
  case dict.get(values, field.key) {
    Error(_) -> Ok(Nil)
    Ok(saved) ->
      case decode.run(saved, decode.optional(decode.dynamic)) {
        Ok(None) -> Ok(Nil)
        _ ->
          case accepts(field.kind, saved, values) {
            True -> Ok(Nil)
            False ->
              Error(
                section <> " " <> field.key <> " must be " <> rule(field.kind),
              )
          }
      }
  }
}

fn accepts(kind: Kind, saved: Dynamic, values: Dict(String, Dynamic)) -> Bool {
  case kind {
    Info(_) -> False
    Whole(_, minimum, maximum) -> within(saved, minimum, maximum)
    Toggle(_) -> decode.run(saved, decode.bool) |> result.is_ok
    Text(_) -> accepts_text(saved)
    Capped(_, minimum, maximum) -> accepts_capped(saved, minimum, maximum)
    Pairs -> accepts_pairs(saved)
    Choices(_, fixed, from) -> accepts_choices(saved, values, fixed, from)
  }
}

fn accepts_text(saved: Dynamic) -> Bool {
  case decode.run(saved, decode.string) {
    Ok(text) ->
      string.trim(text) != "" && string.code_unit_size(text) <= text_limit
    Error(_) -> False
  }
}

fn accepts_capped(saved: Dynamic, minimum: Int, maximum: Int) -> Bool {
  within(saved, minimum, maximum)
  || decode.run(saved, decode.int) == Ok(no_limit)
}

fn accepts_pairs(saved: Dynamic) -> Bool {
  entries(saved, fn(text) {
    string.trim(text) != ""
    && string.code_unit_size(text) <= text_limit
    && !controls(text)
  })
}

fn accepts_choices(
  saved: Dynamic,
  values: Dict(String, Dynamic),
  fixed: List(String),
  from: String,
) -> Bool {
  let names =
    dict.get(values, from)
    |> result.try(fn(raw) {
      decode.run(raw, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Nil)
    })
    |> result.unwrap(dict.new())
  entries(saved, fn(option) {
    list.contains(fixed, option) || dict.has_key(names, option)
  })
}

/// Whether `saved` is at most `map_entries` names to text that `accept`
/// takes.
fn entries(saved: Dynamic, accept: fn(String) -> Bool) -> Bool {
  case decode.run(saved, decode.dict(decode.string, decode.string)) {
    Ok(pairs) ->
      dict.size(pairs) <= map_entries
      && list.all(dict.to_list(pairs), fn(pair) {
        let #(name, text) = pair
        name != ""
        && string.code_unit_size(name) <= map_key_limit
        && !string.contains(name, "=")
        && !list.any(string.to_graphemes(name), fn(grapheme) {
          string.trim(grapheme) == ""
        })
        && !controls(name)
        && accept(text)
      })
    Error(_) -> False
  }
}

fn controls(text: String) -> Bool {
  text
  |> string.to_utf_codepoints
  |> list.any(fn(codepoint) {
    let value = string.utf_codepoint_to_int(codepoint)
    value < 32 || value >= 127 && value < 160
  })
}

fn within(saved: Dynamic, minimum: Int, maximum: Int) -> Bool {
  case decode.run(saved, decode.int) {
    Ok(number) -> number >= minimum && number <= maximum
    Error(_) -> False
  }
}

/// `limit` as a saved value: its number, or `no_limit`.
pub fn limit_value(limit: Limit) -> Int {
  case limit {
    Limited(number) -> number
    Unlimited -> no_limit
  }
}

/// What `kind` accepts, as the end of a sentence.
fn rule(kind: Kind) -> String {
  case kind {
    Info(_) -> "read-only"
    Whole(_, minimum, maximum) ->
      "a whole number from "
      <> int.to_string(minimum)
      <> " to "
      <> int.to_string(maximum)
    Toggle(_) -> "a boolean"
    Text(_) ->
      "text that is not blank, at most "
      <> int.to_string(text_limit)
      <> " bytes"
    Capped(_, minimum, maximum) ->
      "a whole number from "
      <> int.to_string(minimum)
      <> " to "
      <> int.to_string(maximum)
      <> ", or "
      <> int.to_string(no_limit)
      <> " for no limit"
    Pairs ->
      "an object of at most "
      <> int.to_string(map_entries)
      <> " entries mapping names (1 to "
      <> int.to_string(map_key_limit)
      <> " bytes, no whitespace or =) to nonblank text of at most "
      <> int.to_string(text_limit)
      <> " bytes, neither holding control characters"
    Choices(_, fixed, from) ->
      "a choice per row: "
      <> string.join(fixed, ", ")
      <> ", or a name from "
      <> from
  }
}

/// A section nothing declares, `default` when it is missing.
pub fn load(
  name: String,
  decoder: decode.Decoder(a),
  default: a,
) -> Result(a, String) {
  use sections <- result.try(sections(home()))
  case dict.get(sections, name) {
    Error(_) -> Ok(default)
    Ok(value) ->
      decode.run(value, decoder)
      |> result.replace_error("invalid settings in section " <> name)
  }
}

/// Decodes the first non-null section from a settings snapshot.
pub fn first_section(
  sections: Dict(String, Dynamic),
  names: List(String),
  decoder: decode.Decoder(a),
  default: a,
) -> Result(a, String) {
  case
    list.find_map(names, fn(name) {
      use value <- result.try(dict.get(sections, name))
      case decode.run(value, decode.optional(decode.dynamic)) {
        Ok(None) -> Error(Nil)
        _ -> Ok(#(name, value))
      }
    })
  {
    Error(_) -> Ok(default)
    Ok(#(name, value)) ->
      decode.run(value, decoder)
      |> result.replace_error("invalid settings in section " <> name)
  }
}

/// One object section of `extensions.json` under `home`. Missing files or
/// missing sections read as an empty object.
pub fn read_extension_section(
  home: String,
  section: String,
) -> Result(Dict(String, Dynamic), String) {
  use <- bool.guard(
    section == "",
    Error("settings section name cannot be empty"),
  )
  use document <- result.try(settings_documents.read(home, "extensions.json"))
  settings_documents.object(document, section)
}

/// Read one snapshot of the extension settings document.
pub fn sections(home: String) -> Result(Dict(String, Dynamic), String) {
  use bytes <- result.try(read(home))
  json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error("extensions.json must contain a JSON object")
}

/// `$ALBEDO_HOME`, else `~/.albedo`: where extension-owned state belongs.
/// Without `HOME` either, the relative `.albedo`.
pub fn home() -> String {
  case albedo_env.lookup("ALBEDO_HOME") {
    Some(home) -> home
    None ->
      case albedo_env.lookup("HOME") {
        Some(home) -> albedo_file.join(home, ".albedo")
        None -> ".albedo"
      }
  }
}

fn read(home: String) -> Result(BitArray, String) {
  settings_store.lock(home, fn() { read_locked(home) }, fn(failure) {
    Error(settings_store.reason(failure, busy: "settings store is busy"))
  })
}

fn read_locked(home: String) -> Result(BitArray, String) {
  let path = albedo_file.join(home, "extensions.json")
  case file_info.read(path) {
    Error(file_info.Missing) -> Ok(<<"{}">>)
    Error(file_info.Unreadable(_)) ->
      Error("extensions.json is not a readable regular file")
    Ok(info) if info.kind != file_info.Regular ->
      Error("extensions.json is not a readable regular file")
    Ok(info) if info.size > max_bytes -> Error("extensions.json exceeds 1 MiB")
    Ok(_) ->
      case albedo_file.read_prefix(path, max_bytes + 1) {
        Ok(bytes) ->
          case bit_array.byte_size(bytes) <= max_bytes {
            True -> Ok(bytes)
            False -> Error("extensions.json exceeds 1 MiB")
          }
        Error(_) -> Error("could not read extensions.json")
      }
  }
}

/// Where a settings migration renames a key in extensions.json.
pub type Scope {
  Root
  NamedSection(String)
}

/// Rename an existing key under the settings lock. Existing destination values
/// win; unrelated fields survive. Returns whether the key was moved, so a
/// renamed extension keeps its settings and its global default.
pub fn rename_key(
  home: String,
  scope: Scope,
  old: String,
  new: String,
) -> Result(Bool, String) {
  settings_store.lock(
    home,
    fn() { rename_locked(home, scope, old, new) },
    fn(failure) {
      Error(settings_store.reason(failure, busy: "settings store is busy"))
    },
  )
}

fn rename_locked(
  home: String,
  scope: Scope,
  old: String,
  new: String,
) -> Result(Bool, String) {
  use bytes <- result.try(read_locked(home))
  use sections <- result.try(case bytes {
    <<>> -> Ok(dict.new())
    _ -> json_object(bytes, "extensions.json is not a valid settings object")
  })
  let entries = case scope {
    Root -> sections
    NamedSection(name) ->
      case dict.get(sections, name) {
        Ok(section) ->
          decode.run(section, decode.dict(decode.string, decode.dynamic))
          |> result.unwrap(dict.new())
        Error(_) -> dict.new()
      }
  }
  case dict.get(entries, old), dict.has_key(entries, new) {
    Ok(value), False -> {
      let moved = entries |> dict.delete(old) |> dict.insert(new, value)
      let updated = case scope {
        Root -> moved
        NamedSection(name) ->
          dict.insert(sections, name, settings_store.to_dynamic(moved))
      }
      case
        credential_store.write(
          albedo_file.join(home, "extensions.json"),
          settings_store.to_dynamic(updated),
        )
        == Ok(Nil)
      {
        True -> Ok(True)
        False -> Error("could not save extensions.json")
      }
    }
    _, _ -> Ok(False)
  }
}

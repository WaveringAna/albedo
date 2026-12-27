//// Fresh management discovery, independent of prepared commands and prompt state.

import albedo/platform/settings/capability_preferences
import albedo/workspace/instruction_files
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_file
import albedo_sdk/capabilities
import albedo_sdk/extension
import albedo_sdk/skills/catalog as skills
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Extensions {
  Extensions(
    skills: Bool,
    instructions: Bool,
    offerings: List(String),
    fingerprint: String,
  )
}

pub type CandidateKind {
  Extension
  Skill
  Instruction
  Mcp
}

pub fn kind_name(kind: CandidateKind) -> String {
  case kind {
    Extension -> "extension"
    Skill -> "skill"
    Instruction -> "instruction"
    Mcp -> "mcp"
  }
}

pub type Candidate {
  Candidate(
    id: String,
    kind: CandidateKind,
    title: String,
    description: Option(String),
    source: String,
    resolved_source: Option(String),
    preference_key: Option(String),
    valid: Bool,
    diagnostic: Option(String),
    shadowed_by: Option(String),
    global_preference: Option(Bool),
    session_override: Option(Bool),
    effective_enabled: Bool,
    eligible: Bool,
  )
}

pub type Snapshot {
  Snapshot(
    workspace: String,
    revision: String,
    extensions: Extensions,
    diagnostics: List(String),
    candidates: List(Candidate),
  )
}

pub fn extension_state(summaries: List(extension.Summary)) -> Extensions {
  let relevant =
    list.filter(summaries, fn(item) {
      item.name == "skills" || item.name == "instructions"
    })
  let enabled = fn(name) {
    list.any(relevant, fn(item) { item.name == name && item.enabled })
  }
  let offerings =
    summaries
    |> list.filter(fn(item) { item.enabled })
    |> list.flat_map(fn(item) { skills.offerings(item.name, item.plugins) })
  Extensions(
    enabled("skills"),
    enabled("instructions"),
    offerings,
    fingerprint(#(
      offerings,
      list.map(relevant, fn(item) {
        #(item.name, item.enabled, item.overridden, item.global_enabled)
      }),
    )),
  )
}

pub fn inspect(
  workspace: String,
  home: String,
  session: String,
  extensions: Extensions,
  ledger: store.Store,
) -> Result(Snapshot, String) {
  use discovered_skills <- result.try(skills.discover_at(
    workspace,
    skills.native_home(),
    skills.native_builtin(),
  ))
  use discovered_instructions <- result.try(instruction_files.inspect_at(
    workspace,
    instruction_files.home(),
  ))
  use preferences <- result.try(capability_preferences.load(
    home,
    Some(#(storage.host(ledger), session)),
  ))
  use _ <- result.try(capabilities.validate_preferences(preferences))
  use skill_rows <- result.try(
    list.try_map(discovered_skills.candidates, fn(skill) {
      use #(global, override, effective) <- result.try(choices(
        preferences,
        capabilities.Skills,
        skill.name,
      ))
      Ok(Candidate(
        skill.id,
        Skill,
        option.unwrap(skill.name, source_title(skill.source)),
        skill.description,
        skill.source,
        skill.resolved_source,
        skill.name,
        skill.valid,
        skill.diagnostic,
        skill.shadowed_by,
        global,
        override,
        effective,
        skill.eligible
          && effective
          && extensions.skills
          && skills.available(skill.requirements, extensions.offerings),
      ))
    }),
  )
  use instruction_rows <- result.try(
    list.try_map(discovered_instructions.candidates, fn(file) {
      use #(global, override, effective) <- result.try(capabilities.choices(
        preferences,
        capabilities.Instructions,
        file.key,
      ))
      Ok(Candidate(
        file.id,
        Instruction,
        file.display,
        None,
        file.path,
        None,
        Some(file.key),
        file.valid,
        file.diagnostic,
        None,
        global,
        override,
        effective,
        file.valid && effective && extensions.instructions,
      ))
    }),
  )
  let candidates = list.append(skill_rows, instruction_rows)
  let revision =
    fingerprint(#(
      workspace,
      home,
      discovered_skills.fingerprint,
      discovered_instructions.fingerprint,
      extensions.fingerprint,
      preferences,
    ))
  Ok(Snapshot(
    workspace,
    revision,
    extensions,
    discovered_skills.diagnostics,
    candidates,
  ))
}

fn choices(
  preferences: capabilities.Preferences,
  kind: capabilities.CapabilityKind,
  key: Option(String),
) -> Result(#(Option(Bool), Option(Bool), Bool), String) {
  case key {
    None -> Ok(#(None, None, True))
    Some(key) -> capabilities.choices(preferences, kind, key)
  }
}

/// The uppercase hex SHA-256 of `value`'s deterministic external term.
fn fingerprint(value: a) -> String {
  term_codec.encode_deterministic(value)
  |> digest.sha256
  |> bit_array.base16_encode
}

/// A skill's directory name when the source is its `SKILL.md`, else the
/// source's own file name.
fn source_title(source: String) -> String {
  case albedo_file.basename(source) {
    "SKILL.md" -> albedo_file.basename(albedo_file.dirname(source))
    name -> name
  }
}

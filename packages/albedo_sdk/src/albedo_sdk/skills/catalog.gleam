//// Immutable Agent Skills catalog snapshots and on-demand activation.

import albedo_env

import albedo_sdk/priv
import albedo_sdk/skills/files
import albedo_wire/common
import albedo_wire/unreferenced
import gleam/bit_array
import gleam/bool
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// Loads this module, whose code names the constructors a submission's skill
/// load holds: loading it creates their atoms, which a safe `binary_to_term` of
/// a persisted term needs (robot-docs/migrations.md, "Persisted terms"). A
/// decoder calls it before decoding, so a rename breaks the build instead of
/// the decode.
pub fn preload() -> Nil {
  Nil
}

pub type SkillScope {
  BuiltIn
  Workspace
  User
}

pub fn wire_scope(scope: SkillScope) -> common.SkillScope {
  case scope {
    BuiltIn -> common.SkillScopeBuiltIn
    Workspace -> common.SkillScopeWorkspace
    User -> common.SkillScopeUser
  }
}

pub fn scope_name(scope: SkillScope) -> String {
  common.skill_scope_to_string(wire_scope(scope))
}

pub fn parse_scope(name: String) -> Result(SkillScope, Nil) {
  case common.skill_scope_from_string(name) {
    Ok(common.SkillScopeBuiltIn) -> Ok(BuiltIn)
    Ok(common.SkillScopeWorkspace) -> Ok(Workspace)
    Ok(common.SkillScopeUser) -> Ok(User)
    Ok(common.SkillScopeEmpty) | Error(Nil) -> Error(Nil)
  }
}

pub type Skill {
  Skill(
    name: String,
    description: String,
    path: String,
    resolved_directory: String,
    resolved_source: String,
    selection_identity: String,
    requirements: List(String),
    /// Where the skill was discovered: "workspace", "user", or "built-in".
    scope: SkillScope,
  )
}

pub type Catalog {
  Catalog(skills: List(Skill), diagnostics: List(String))
}

pub type Candidate =
  files.Candidate

pub type Discovery {
  Discovery(
    candidates: List(Candidate),
    diagnostics: List(String),
    truncated: Bool,
    fingerprint: String,
  )
}

pub fn discover_at(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Discovery, String) {
  files.discover(workspace, home, builtin)
  |> result.map(fn(found) {
    Discovery(
      found.candidates,
      found.diagnostics,
      found.truncated,
      found.fingerprint,
    )
  })
}

pub type Command {
  Command(name: String, description: String, command: String, source: String)
}

pub type Activation {
  Activation(
    name: String,
    description: String,
    source: String,
    scope: SkillScope,
    arguments: String,
    instructions: String,
  )
}

pub type Page {
  Page(
    encoding: String,
    content: String,
    next_offset: Int,
    truncated: Bool,
    size: Int,
    path: String,
  )
}

pub type Resources {
  Resources(names: List(String), truncated: Bool, diagnostics: List(String))
}

const reserved_commands = [
  "a",
  "agents",
  "compact",
  "context",
  "exit",
  "extensions",
  "fork",
  "login",
  "model",
  "mouse",
  "new",
  "plugins",
  "q",
  "quit",
  "sessions",
  "status",
  "t",
  "thinking",
  "tree",
  "v",
  "verbose",
  "workspace",
]

/// Explicit home and built-in root make tests and embedders independent of the
/// daemon account and install; an empty `builtin` ships no built-in skills.
/// `readable` answers the directory to read `workspace`'s project skills from,
/// such as a remote workspace's daemon-side mirror, or why there is none right
/// now. Then only the home and built-in directories are scanned (native
/// discovery takes "" as no project), and a diagnostic says so.
pub fn scan_at(
  workspace: String,
  home: String,
  builtin: String,
  readable readable: fn(String) -> Result(String, String),
) -> Result(Catalog, String) {
  let #(project, skipped) = case readable(workspace) {
    Ok(dir) -> #(dir, [])
    Error(why) -> #("", ["project skills skipped: " <> why])
  }
  use selection <- result.try(files.select(project, home, builtin))
  Ok(Catalog(
    list.map(selection.skills, fn(v) {
      Skill(
        v.name,
        v.description,
        v.source,
        v.resolved_directory,
        v.resolved_source,
        v.selection_identity,
        v.requirements,
        scope(v.source, project, builtin),
      )
    }),
    list.append(skipped, selection.diagnostics),
  ))
}

/// The discovery root an installed `SKILL.md` path sits under. Native
/// discovery joins the roots it scans lexically, so a prefix decides it.
fn scope(path: String, project: String, builtin: String) -> SkillScope {
  let under = fn(root) {
    let prefix = case string.ends_with(root, "/") {
      True -> root
      False -> root <> "/"
    }
    root != "" && string.starts_with(path, prefix)
  }
  case under(builtin), under(project) {
    True, _ -> BuiltIn
    False, True -> Workspace
    False, False -> User
  }
}

pub fn only(catalog: Catalog, names: List(String)) -> Catalog {
  Catalog(
    list.filter(catalog.skills, fn(skill) { list.contains(names, skill.name) }),
    catalog.diagnostics,
  )
}

pub fn commands(catalog: Catalog) -> List(Command) {
  list.map(catalog.skills, fn(skill) {
    Command(skill.name, skill.description, command_name(skill.name), skill.path)
  })
}

pub fn command_name(name: String) -> String {
  case list.contains(reserved_commands, name) {
    True -> "/skill:" <> name
    False -> "/" <> name
  }
}

pub fn context(catalog: Catalog) -> String {
  let skill_xml =
    catalog.skills
    |> list.map(fn(skill) {
      "  <skill>\n"
      <> "    <name>"
      <> xml_escape(skill.name)
      <> "</name>\n"
      <> "    <description>"
      <> xml_escape(skill.description)
      <> "</description>\n"
      <> "    <location>"
      <> xml_escape(skill.path)
      <> "</location>\n"
      <> "    <command>"
      <> xml_escape(command_name(skill.name))
      <> "</command>\n"
      <> "  </skill>"
    })
    |> string.join("\n")
  let diagnostic_xml = case catalog.diagnostics {
    [] -> ""
    values ->
      "\n  <diagnostics>\n"
      <> {
        values
        |> list.map(fn(value) {
          "    <diagnostic>" <> xml_escape(value) <> "</diagnostic>"
        })
        |> string.join("\n")
      }
      <> "\n  </diagnostics>"
  }
  "<available_skills>\n"
  <> skill_xml
  <> diagnostic_xml
  <> "\n</available_skills>"
}

pub fn activate(
  catalog: Catalog,
  name: String,
  arguments: String,
) -> Result(Activation, String) {
  use skill <- result.try(find(catalog, name))
  use #(loaded_name, loaded_description, source, instructions) <- result.try(
    files.activate(recorded(skill)),
  )
  Ok(Activation(
    loaded_name,
    loaded_description,
    source,
    skill.scope,
    arguments,
    instructions,
  ))
}

/// A user slash activation submits this as the single model-visible user input.
/// JSON quoting makes the instruction, source, and opaque arguments boundaries exact.
pub fn activation_prompt(activation: Activation) -> String {
  activation_preamble
  <> json.to_string(
    json.object([
      #("type", json.string("skill_activation")),
      #("name", json.string(activation.name)),
      #("description", json.string(activation.description)),
      #("source", json.string(activation.source)),
      #("scope", json.string(scope_name(activation.scope))),
      #("arguments", json.string(activation.arguments)),
      #("instructions", json.string(activation.instructions)),
    ]),
  )
}

/// One message with the skills it mentions, sent as the single model-visible
/// user input. The message appears once, for the model and for session naming
/// and previews; each skill brings only what identifies and instructs it.
pub fn mention_prompt(
  message: String,
  activations: List(Activation),
) -> String {
  case activations {
    [] -> message
    _ ->
      mention_preamble
      <> json.to_string(
        json.object([
          #("type", json.string("skill_mentions")),
          #("message", json.string(message)),
          #(
            "skills",
            json.array(activations, fn(activation) {
              json.object([
                #("name", json.string(activation.name)),
                #("description", json.string(activation.description)),
                #("source", json.string(activation.source)),
                #("scope", json.string(scope_name(activation.scope))),
                #("instructions", json.string(activation.instructions)),
              ])
            }),
          ),
        ]),
      )
  }
}

const mention_preamble =
  "The user's message and the Agent Skills it explicitly requested follow as JSON. Apply each skill's instructions to the message. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

const activation_preamble =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

/// One skill a session loaded: its name, scope, and installed `SKILL.md`.
pub type Load {
  Load(name: String, scope: SkillScope, source: String)
}

pub fn load_json(load: Load) -> json.Json {
  unreferenced.encode_skill_load(unreferenced.SkillLoad(
    name: load.name,
    scope: wire_scope(load.scope),
    source: load.source,
  ))
}

pub fn activation_loaded(activation: Activation) -> Load {
  Load(activation.name, activation.scope, activation.source)
}

/// What a user's slash activation shows in the transcript: `/<command> <arguments>`.
pub fn activation_display(activation: Activation) -> String {
  slash_line(activation.name, activation.arguments)
}

fn slash_line(name: String, arguments: String) -> String {
  case arguments {
    "" -> command_name(name)
    _ -> command_name(name) <> " " <> arguments
  }
}

pub fn resources(catalog: Catalog, name: String) -> Result(Resources, String) {
  use skill <- result.try(find(catalog, name))
  files.list_resources(recorded(skill))
  |> result.map(fn(v) { Resources(v.0, v.1, v.2) })
}

pub fn read(
  catalog: Catalog,
  name: String,
  resource: String,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use skill <- result.try(find(catalog, name))
  files.read_resource(recorded(skill), resource, offset, limit)
  |> result.map(fn(v) {
    Page(v.encoding, v.content, v.next_offset, v.truncated, v.size, v.path)
  })
}

pub fn find_load(catalog: Catalog, name: String) -> Result(Load, String) {
  find(catalog, name)
  |> result.map(fn(skill) { Load(skill.name, skill.scope, skill.path) })
}

fn find(catalog: Catalog, name: String) -> Result(Skill, String) {
  list.find(catalog.skills, fn(skill) { skill.name == name })
  |> result.replace_error("unknown skill name; the session catalog lists them")
}

pub fn native_home() -> String {
  albedo_env.get("HOME")
}

/// Skills shipped with albedo live in priv/skills. The empty string, when
/// there is no priv directory, ships none.
pub fn native_builtin() -> String {
  files.builtin_root(priv.shipped("skills"))
}

fn recorded(skill: Skill) -> files.Recorded {
  files.Recorded(
    skill.name,
    skill.description,
    skill.path,
    skill.resolved_directory,
    skill.resolved_source,
    skill.selection_identity,
    skill.requirements,
  )
}

/// `value` with XML's five special characters escaped and every character
/// XML 1.0 cannot hold replaced by U+FFFD.
fn xml_escape(value: String) -> String {
  case bit_array.to_string(bit_array.from_string(value)) {
    Error(Nil) -> "[invalid text]"
    Ok(_) ->
      value
      |> string.to_utf_codepoints
      |> list.map(escape_xml_codepoint)
      |> string.concat
  }
}

fn escape_xml_codepoint(codepoint: UtfCodepoint) -> String {
  case string.utf_codepoint_to_int(codepoint) {
    0x26 -> "&amp;"
    0x3C -> "&lt;"
    0x3E -> "&gt;"
    0x22 -> "&quot;"
    0x27 -> "&apos;"
    scalar -> valid_xml_codepoint(codepoint, scalar)
  }
}

fn valid_xml_codepoint(codepoint: UtfCodepoint, scalar: Int) -> String {
  use <- bool.guard(when: !is_xml_char(scalar), return: "\u{FFFD}")
  string.from_utf_codepoints([codepoint])
}

fn is_xml_char(scalar: Int) -> Bool {
  scalar == 9
  || scalar == 10
  || scalar == 13
  || in_range(scalar, 0x20, 0xD7FF)
  || in_range(scalar, 0xE000, 0xFFFD)
  || in_range(scalar, 0x10000, 0x10FFFF)
}

fn in_range(value: Int, low: Int, high: Int) -> Bool {
  value >= low && value <= high
}

/// A named extension and the kinds of plugins it supplies.
pub fn offerings(name: String, kinds: List(String)) -> List(String) {
  [name, ..list.map(kinds, fn(kind) { "plugin:" <> kind })]
}

/// Both session preparation and management discovery use the same rule.
pub fn available(requirements: List(String), offerings: List(String)) -> Bool {
  list.all(requirements, list.contains(offerings, _))
}

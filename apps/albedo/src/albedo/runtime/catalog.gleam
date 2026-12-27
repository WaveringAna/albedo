//// Fresh native discovery. Reading it does not prepare a kernel or invoke a command.

import albedo/assembly/composition/capability_catalog
import albedo/assembly/composition/selection
import albedo/assembly/composition/shelves
import albedo/generated/sql/runtime/catalog_sql
import albedo/platform/refusal
import albedo/platform/settings/capability_preferences
import albedo/platform/settings/composition
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_prompts
import albedo/workspace/instruction_files
import albedo/workspace/project_files
import albedo/workspace/worktree
import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_bytes/term_codec
import albedo_protect
import albedo_sdk/capabilities
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/links
import albedo_sdk/peers
import albedo_sdk/prompts
import albedo_sdk/settings_store
import albedo_sdk/skills/catalog as skills
import albedo_sdk/skills/files as skill_files
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Candidate {
  Candidate(
    id: String,
    kind: capability_catalog.CandidateKind,
    title: String,
    description: String,
    source: String,
    resolved_source: Option(String),
    preference_key: Option(String),
    valid: Bool,
    eligible: Bool,
    effective_enabled: Bool,
    global_preference: Option(Bool),
    session_override: Option(Bool),
    shadowed_by: Option(String),
    dependencies: List(String),
    diagnostic: Option(String),
    metadata: Option(extension.Summary),
  )
}

pub type Snapshot {
  Snapshot(
    workspace: String,
    revision: String,
    candidates: List(Candidate),
    diagnostics: List(String),
    /// Captured source and capability facts used to prepare a composition.
    basis: String,
  )
}

pub type Inventory {
  Inventory(
    ledger: store.Store,
    /// The harness base, composed ahead of every selection.
    base: extension.Extension,
    installed: List(extension.Extension),
    quarantined: List(extension.Quarantined),
    defaults: List(String),
    /// History and workspace followers, quarantined extensions included.
    followers: List(follow.Follower),
    /// Typed peer service registry created for this runtime.
    peers: peers.Peers,
  )
}

/// Why a read of a session's discovery or inputs gave no result.
pub type Failure {
  /// The session has no row.
  SessionMissing
  /// The inputs or loaded composition moved while the read ran, so its result
  /// is stale and the read repeats.
  Superseded(Stage)
  Failed(String)
}

/// What a superseded read was doing when its inputs moved.
pub type Stage {
  LoadedComposition
  Discovery
  Observation
}

/// The sentence for a failure, for callers that only show or log it.
pub fn failure_text(failure: Failure) -> String {
  case failure {
    SessionMissing -> "session not found"
    Superseded(LoadedComposition) ->
      "loaded composition changed during observation"
    Superseded(Discovery) -> "composition inputs changed during discovery"
    Superseded(Observation) -> "composition inputs changed during observation"
    Failed(reason) -> reason
  }
}

/// The refusal a request gets for a failure: a vanished session is not found.
pub fn refuse(failure: Failure) -> refusal.Refusal {
  case failure {
    SessionMissing -> refusal.SessionNotFound
    _ -> refusal.Unavailable(failure_text(failure))
  }
}

fn failed(result: Result(a, String)) -> Result(a, Failure) {
  result.map_error(result, Failed)
}

pub type Inputs {
  /// `saved` keys the stored choices and settings alone; `key` adds the
  /// contents of every discovered source file and the session workspace's
  /// link group.
  Inputs(key: String, basis: String, saved: String)
}

/// Actual saved revisions and source contents, without parsing candidate rows.
/// This is a private runtime observation key, not a wire revision.
pub fn inputs(
  home: String,
  inventory: Inventory,
  id: String,
) -> Result(Inputs, Failure) {
  use choices <- result.try(saved_choices(inventory, id))
  use group <- result.try(link_group(inventory, choices.0))
  use saved <- result.try(native_saved(home) |> failed)
  use sources <- result.try(
    walk_sources(
      home,
      project_files.observed(choices.0) |> option.unwrap(""),
      instruction_files.home(),
      skills.native_builtin(),
      option.is_some(extension.mcp_servers(inventory.installed)),
      case choices.3 {
        Some(value) -> !value.has_system
        None -> True
      },
    )
    |> failed,
  )
  Ok(Inputs(
    fingerprint_term(#(choices, group, sources.0)),
    sources.1,
    fingerprint_term(#(choices, saved)),
  ))
}

/// The `saved` part of `inputs`, without reading any skill, instruction, or
/// MCP source file.
pub fn saved_key(
  home: String,
  inventory: Inventory,
  id: String,
) -> Result(String, Failure) {
  use choices <- result.try(saved_choices(inventory, id))
  use saved <- result.try(native_saved(home) |> failed)
  Ok(fingerprint_term(#(choices, saved)))
}

/// The workspaces linked with `workspace`, with their worktrees, as
/// extensions read the group while they prepare (memory's snapshot holds
/// each member's memory). A link made while a session prepares usually
/// changes the key between `preparation.build_cached`'s two reads, so the
/// recheck refuses the composition that read the old group. One made after
/// the second read, or undone between the two, is not seen
/// (robot-docs/runtime.md, "Preparation and kernels").
fn link_group(
  inventory: Inventory,
  workspace: String,
) -> Result(List(String), Failure) {
  store.snapshot(inventory.ledger, fn(db) {
    Ok(links.members(db, worktree.origins(), workspace))
  })
  |> failed
}

fn saved_choices(
  inventory: Inventory,
  id: String,
) -> Result(
  #(
    String,
    Int,
    List(#(String, String, String, Bool)),
    Option(prompts.Metadata),
  ),
  Failure,
) {
  store.snapshot(inventory.ledger, fn(db) {
    use config <- result.try(
      catalog_sql.session_config_revision(db:, id:)
      |> failed
      |> albedo_sqlite.first(missing: SessionMissing),
    )
    use choices <- result.try(
      session_configuration.choices_in(db, id) |> failed,
    )
    use persona <- result.map(
      session_prompts.read_metadata_in(db, id) |> failed,
    )
    #(
      config.cwd,
      config.config_revision,
      list.map(choices, fn(choice) {
        #(choice.kind, choice.candidate, choice.preference_key, choice.enabled)
      }),
      persona,
    )
  })
}

const saved_files = [
  "extensions.json",
  "capabilities.json",
  "creds.json",
  "settings-revisions.json",
]

/// The saved settings documents, read under the settings lock. The outer
/// error is a document that could not be read. The inner one is the lock's
/// own answer, such as a busy store, which keys the saved state like any
/// other value.
fn saved_documents(
  home: String,
) -> Result(Result(List(#(String, Dict(String, Dynamic))), String), String) {
  albedo_protect.attempt(fn() {
    settings_store.with_lock(home, fn() {
      Ok(
        list.map(saved_files, fn(name) {
          #(name, settings_store.read(home, name))
        }),
      )
    })
  })
  |> result.replace_error(unavailable)
}

const unavailable = "composition inputs are unavailable"

/// The saved settings alone, without walking skill or instruction files.
fn native_saved(home: String) -> Result(String, String) {
  saved_documents(home) |> result.map(term_fingerprint)
}

/// The private owner key of a session's inputs: exact relevant inputs, never
/// an age or mtime. Secret contents take part in the key but never in a
/// public wire revision. The second key is the basis that loaded plugins
/// depend on. The e2e observation probe counts calls to this function.
fn walk_sources(
  home: String,
  workspace: String,
  sources_home: String,
  builtin: String,
  has_mcp: Bool,
  legacy_prompts: Bool,
) -> Result(#(String, String), String) {
  use saved <- result.try(saved_documents(home))
  use saved <- result.try(saved |> result.replace_error(unavailable))
  albedo_protect.attempt(fn() {
    let files = #(
      skill_files.inputs(workspace, sources_home, builtin),
      instruction_files.inputs(workspace, sources_home, legacy_prompts),
    )
    let section = fn(file, key) {
      list.key_find(saved, file)
      |> result.try(dict.get(_, key))
      |> result.unwrap(settings_store.to_dynamic(dict.new()))
    }
    // Effective extension names are captured separately by preparation.
    // Provider credentials and unrelated defaults are not loaded plugins.
    let servers = case has_mcp {
      True ->
        Some(#(section("extensions.json", "mcp"), section("creds.json", "mcp")))
      False -> None
    }
    let basis = #(files, servers, section("capabilities.json", "global"))
    #(term_fingerprint(#(saved, files)), term_fingerprint(basis))
  })
  |> result.replace_error(unavailable)
}

fn term_fingerprint(term: a) -> String {
  term_codec.encode_deterministic(term) |> digest.sha256 |> digest.hex
}

pub fn inspect(
  home: String,
  inventory: Inventory,
  id: String,
) -> Result(Snapshot, Failure) {
  use observed_inputs <- result.try(inputs(home, inventory, id))
  inspect_with(home, inventory, id, observed_inputs)
}

/// `inspect` for a caller that already read `observed_inputs` and rechecks
/// them afterwards, so the source files are not walked a second time.
pub fn inspect_with(
  home: String,
  inventory: Inventory,
  id: String,
  observed_inputs: Inputs,
) -> Result(Snapshot, Failure) {
  use captured <- result.try(
    conversation.capture(inventory.ledger, id)
    |> result.map_error(fn(error) {
      case error {
        refusal.SessionNotFound -> SessionMissing
        _ -> Failed(refusal.explain(error))
      }
    }),
  )
  use snapshot <- result.try(
    read_snapshot(home, inventory, id, observed_inputs, captured) |> failed,
  )
  use after <- result.try(inputs(home, inventory, id))
  case after.key == observed_inputs.key {
    True -> Ok(snapshot)
    False -> Error(Superseded(Discovery))
  }
}

fn read_snapshot(
  home: String,
  inventory: Inventory,
  id: String,
  observed_inputs: Inputs,
  captured: conversation.CapturedInfo,
) -> Result(Snapshot, String) {
  use summaries <- result.try(selection.summaries(
    inventory.ledger,
    inventory.installed,
    inventory.quarantined,
    inventory.defaults,
    id,
    None,
  ))
  use files <- result.try(capability_catalog.inspect(
    project_files.observed(captured.info.cwd) |> option.unwrap(""),
    home,
    id,
    capability_catalog.extension_state(summaries),
    inventory.ledger,
  ))
  let mcp = extension.mcp_servers(inventory.installed)
  use definitions <- result.try(case mcp {
    Some(owner) -> owner.definitions(home)
    None -> Ok([])
  })
  use preferences <- result.try(capability_preferences.load(
    home,
    Some(#(storage.host(inventory.ledger), id)),
  ))
  let titles =
    inventory.installed
    |> list.map(fn(item) { #(item.name, shelves.title(item)) })
    |> dict.from_list
  let extensions =
    list.map(summaries, fn(summary) {
      Candidate(
        summary.name,
        capability_catalog.Extension,
        dict.get(titles, summary.name)
          |> result.lazy_unwrap(fn() { scalars.take(summary.name, 256) }),
        summary.description,
        "installed",
        None,
        Some(summary.name),
        summary.quarantined == None,
        summary.quarantined == None,
        summary.enabled,
        Some(summary.global_enabled),
        case summary.overridden {
          True -> Some(summary.enabled)
          False -> None
        },
        None,
        summary.requires,
        summary.quarantined,
        Some(summary),
      )
    })
  let file_revision = files.revision
  let diagnostics = files.diagnostics
  let files =
    list.map(files.candidates, fn(candidate) {
      Candidate(
        candidate.id,
        case candidate.kind {
          capability_catalog.Skill -> capability_catalog.Skill
          _ -> capability_catalog.Instruction
        },
        candidate.title,
        option.unwrap(candidate.description, ""),
        candidate.source,
        candidate.resolved_source,
        candidate.preference_key,
        candidate.valid,
        candidate.eligible,
        candidate.effective_enabled,
        candidate.global_preference,
        candidate.session_override,
        candidate.shadowed_by,
        [],
        candidate.diagnostic,
        None,
      )
    })
  let mcp_enabled =
    list.any(summaries, fn(summary) { summary.name == "mcp" && summary.enabled })
  use servers <- result.try(
    list.try_map(definitions, fn(definition) {
      use choices <- result.try(capabilities.choices(
        preferences,
        capabilities.Mcp,
        definition.0,
      ))
      Ok(Candidate(
        definition.0,
        capability_catalog.Mcp,
        definition.0,
        "MCP server",
        "settings",
        None,
        Some(definition.0),
        True,
        definition.1 && mcp_enabled && choices.2,
        definition.1 && mcp_enabled && choices.2,
        choices.0,
        choices.1,
        None,
        ["mcp"],
        None,
        None,
      ))
    }),
  )
  let candidates = list.append(extensions, files) |> list.append(servers)
  use settings_revision <- result.try(composition.composition_revision(
    home,
    mcp,
  ))
  let revision =
    fingerprint_term(#(
      captured.info.cwd,
      file_revision,
      settings_revision,
      candidates,
    ))
  let basis =
    fingerprint_term(#(
      captured.info.cwd,
      observed_inputs.basis,
      candidates
        |> list.filter(fn(candidate) {
          candidate.kind != capability_catalog.Extension
        })
        |> list.map(fn(candidate) {
          #(
            candidate.kind,
            candidate.preference_key,
            candidate.session_override,
          )
        }),
    ))
  Ok(Snapshot(captured.info.cwd, revision, candidates, diagnostics, basis))
}

/// A composition revision describes captured inputs and actual selected
/// extensions, independently of the management discovery validator.
pub fn composition_revision(
  snapshot: Snapshot,
  selected: List(String),
) -> String {
  fingerprint_term(#(snapshot.basis, list.sort(selected, string.compare)))
}

/// The lowercase hex SHA-256 of `value`.
pub fn fingerprint(value: String) -> String {
  bit_array.from_string(value) |> digest.sha256 |> digest.hex
}

fn fingerprint_term(value: a) -> String {
  term_codec.encode_deterministic(value) |> digest.sha256 |> digest.hex
}

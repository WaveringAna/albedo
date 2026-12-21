//// Session metadata and persisted stage values, shared without storage access.
//// The facts core's `sessions` table answers through `sdk/core_tables` are
//// typed here, below every module that reads them.

import albedo_model as types
import albedo_sdk/prompts
import gleam/option.{type Option}

/// What a session is called: the name someone gave it (`""` for none), its
/// family name when it is a child, and its title. Each caller chooses its
/// own precedence among them.
pub type Names {
  Names(id: String, given: String, family: Option(String), title: String)
}

/// A session's names with its stored `cwd` and its `workspace`, the
/// workspace it asked to move to when it has one and its `cwd` otherwise.
pub type Summary {
  Summary(names: Names, cwd: String, workspace: String)
}

/// Whether a transfer is still importing a session, and whether it moved
/// to another daemon.
pub type Standing {
  Standing(importing: Bool, moved: Bool)
}

/// Whether a person pinned a session, and how many prompt tokens its latest
/// request used, when it recorded any.
pub type ContextUse {
  ContextUse(pinned: Bool, prompt_tokens: Option(Int))
}

/// Full immutable prompt snapshot bound to a session.
pub type PromptSnapshot {
  PromptSnapshot(
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

/// Snapshot of a session's identity, prompt metadata, and family standing.
pub type AgentSnapshot {
  AgentSnapshot(
    id: String,
    name: String,
    cwd: String,
    role: Option(String),
    started_by: Option(String),
    pinned: Bool,
    prompt_tokens: Option(Int),
    prompts: Option(prompts.Metadata),
    assistant_name: Option(String),
    parent: Option(String),
    parent_name: Option(String),
    depth: Option(Int),
    closed: Bool,
  )
}

pub type Info {
  Info(
    id: String,
    title: String,
    cwd: String,
    provider: String,
    model: String,
    protocol: types.Protocol,
    stage: Stage,
    last_assistant_at: Option(Int),
    effort: Option(String),
    tier: Option(String),
    fast: Bool,
    cyber_access: Option(String),
    prompts: Option(prompts.Metadata),
    assistant_name: Option(String),
  )
}

/// Persisted session stage. Interrupted and Importing are not resumable;
/// Importing identifies rows inserted by a transfer before activation.
pub type Stage {
  Idle
  Model
  Tool
  Interrupted
  Importing
}

/// The stored and reported spelling of a stage.
pub fn stage_name(stage: Stage) -> String {
  case stage {
    Idle -> "idle"
    Model -> "model"
    Tool -> "tool"
    Interrupted -> "interrupted"
    Importing -> "importing"
  }
}

pub fn parse_stage(name: String) -> Result(Stage, Nil) {
  case name {
    "idle" -> Ok(Idle)
    "model" -> Ok(Model)
    "tool" -> Ok(Tool)
    "interrupted" -> Ok(Interrupted)
    "importing" -> Ok(Importing)
    _ -> Error(Nil)
  }
}

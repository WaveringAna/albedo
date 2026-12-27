//// Submitted inputs, their inbox metadata and their persisted payloads.

import albedo/records/storage/operations
import albedo_bytes/term_codec
import albedo_model as types
import albedo_sdk/letter as mail_value
import albedo_sdk/skills/catalog as skills_catalog
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/option.{type Option}
import gleam/string

/// Who submitted a turn. Every submission is a row in the session's inbox
/// (`inbox`), marked delivered when its input commits; its stored kind
/// (`kind`) decides how it reaches a turn.
pub type Source {
  Chat
  Scheduled
  JobWake
  /// A letter: letters between agents steer a running turn; webhooks and
  /// events delivered after the turn wait in the queue until it ends.
  Mail(id: String, kind: mail_value.Kind)
  IsolatedEvent(id: String)
  /// Something an extension tells the agent, such as a user's work ledger
  /// change. `origin` labels it in the transcript.
  Note(origin: String)
  /// A finished human shell command's receipt.
  Shell(id: String)
  Continue
  /// An editor prompt through an ACP attachment. It is the only member of
  /// its turn: it never steers a running turn, and nothing joins its own.
  Acp
}

pub type Submission {
  Submission(
    /// What the transcript view shows; an activation may display less than it sends.
    display: String,
    /// What the model receives.
    text: String,
    client_id: String,
    source: Source,
    images: List(types.Image),
    submission_id: Option(String),
    operation_id: Option(String),
    /// Original human text for naming, excluding ACP resource metadata.
    title_text: Option(String),
    /// Names and sizes of attached files; `text` alone carries their paths.
    files: List(operations.FileMetadata),
    /// The skill a slash activation loads.
    skill: Option(skills_catalog.Load),
  )
}

/// The bytes a submission is stored as in its inbox row's `payload`.
pub fn encode(submission: Submission) -> BitArray {
  term_codec.encode(submission)
}

/// Decode a saved submission. Submissions saved before title text, attached
/// files or a loaded skill lack those fields, which read as absent.
pub fn decode(payload: BitArray) -> Submission {
  // Create the record tag before a safe decode in a fresh VM.
  let tag = atom.to_dynamic(atom.create("submission"))
  let saved = safe_term(payload)
  let current = case saved_fields(saved, tag) {
    8 ->
      saved
      |> append_element(atom.to_dynamic(atom.create("none")))
      |> append_element(dynamic.list([]))
      |> append_element(atom.to_dynamic(atom.create("none")))
    9 ->
      saved
      |> append_element(dynamic.list([]))
      |> append_element(atom.to_dynamic(atom.create("none")))
    10 -> append_element(saved, atom.to_dynamic(atom.create("none")))
    _ -> saved
  }
  unsafe_coerce(current)
}

/// The size of a saved `submission` record, or 0 for any other term.
fn saved_fields(term: Dynamic, tag: Dynamic) -> Int {
  use <- bool.guard(when: !is_tuple(term), return: 0)
  let size = tuple_size(term)
  case size > 0 && element(1, term) == tag {
    True -> size
    False -> 0
  }
}

/// A safe decode refuses an atom nobody created yet, and a submission's
/// constructor names exist only once modules that use them are loaded: early
/// in startup (a storage migration) they may not be. This module names its
/// own; the others hold the images, letter kinds, attached files and skill
/// loads.
fn safe_term(payload: BitArray) -> Dynamic {
  let _types = types.preload()
  let _mail = mail_value.preload()
  let _operations = operations.preload()
  let _skills = skills_catalog.preload()
  case term_codec.decode_safe(payload) {
    Ok(term) -> term
    Error(Nil) -> {
      // nolint: avoid_panic -- Public non-Result decode API; persisted submission bytes are written by encode.
      panic as "corrupt persisted turn submission payload"
    }
  }
}

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(term: Dynamic) -> Int

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "erlang", "append_element")
fn append_element(tuple: Dynamic, value: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_coerce(value: Dynamic) -> a

pub fn source_name(source: Source) -> String {
  case source {
    Chat -> "chat"
    Scheduled -> "scheduled"
    JobWake -> "job"
    Mail(_, mail_value.Webhook) -> "webhook"
    Mail(_, mail_value.Event) | IsolatedEvent(_) -> "event"
    Mail(..) -> "mail"
    Note(origin) -> origin
    Shell(_) -> "shell"
    Continue -> "continue"
    Acp -> "acp"
  }
}

/// The inbox kind a submission is stored as.
pub fn kind(source: Source) -> mail_value.Kind {
  case source {
    Chat | Scheduled -> mail_value.Input(mail_value.Typed)
    Continue -> mail_value.Input(mail_value.Continued)
    Acp -> mail_value.Input(mail_value.Editor)
    Shell(_) -> mail_value.Input(mail_value.Shelled)
    Mail(_, kind) -> kind
    IsolatedEvent(_) -> mail_value.Event
    Note(_) -> mail_value.Note
    JobWake -> mail_value.Job
  }
}

/// When a submission the session stores itself is read: its kind's default.
pub fn delivery(source: Source) -> mail_value.Delivery {
  case source {
    IsolatedEvent(_) -> mail_value.Alone
    _ -> mail_value.default_delivery(kind(source))
  }
}

/// One row waiting in the inbox as the queue's rules see them: its id, its
/// kind, when it is read, and the bytes it stores.
pub type Queued {
  Queued(
    id: String,
    kind: mail_value.Kind,
    delivery: mail_value.Delivery,
    bytes: Int,
    created_at: Int,
    event_until: Option(Int),
  )
}

/// Text or images within the prompt size limits. An activation whose display
/// differs from its text may send a larger body.
pub fn bounded(submission: Submission) -> Bool {
  let maximum = case submission.display == submission.text {
    True -> 1_048_576
    False -> 2_200_000
  }
  { string.trim(submission.text) != "" || submission.images != [] }
  && string.code_unit_size(submission.text) <= maximum
  && string.code_unit_size(submission.display) <= 1_048_576
}

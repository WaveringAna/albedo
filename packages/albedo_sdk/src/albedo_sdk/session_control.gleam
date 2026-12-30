//// Typed operations on the daemon's session coordinator: start a child or a
//// peer, stop or close one, see whether it runs, and list models. The
//// coordinator is the daemon's session registry. Its admission semantics stay
//// with that owner. The host passes it to extensions as a `Control` in
//// `host.Context.control` and `extension.Daemon.control`. Extensions call the
//// typed functions below with that `Control` and never send `Op` values
//// themselves.

import albedo_sdk/prompts
import albedo_sdk/session_identity
import albedo_sdk/session_info
import gleam/json
import gleam/option.{type Option}
import gleam/result

/// What the coordinator is asked. Only this module and the daemon build these.
pub type Op {
  /// `parent` starts a child named `name` on `model` ("" for its own) with
  /// `task` as its first letter. An optional `effort` overrides the model's
  /// default reasoning effort. `tier` is one the model's provider offers, and
  /// may cost more, so None is never filled in from the parent.
  Spawn(
    parent: String,
    name: String,
    task: String,
    model: String,
    effort: Option(String),
    tier: Option(String),
    cwd: String,
    verifier: String,
    visit: Option(String),
    cyber_access: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
  /// Start a root peer owned by the caller.
  Start(
    caller: String,
    task: String,
    name: String,
    model: String,
    cwd: String,
    role: String,
    effort: Option(String),
    tier: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
  /// Switch an owned session at its next model request. A model other than
  /// the session's own drops its tier unless `tier` names one.
  Switch(caller: String, session: String, model: String, tier: Option(String))
  /// Interrupt a running turn; the session and its work stay.
  Stop(session: String)
  /// Stop, mark closed, and release the kernel. Transcript and files stay.
  Close(session: String)
  /// Whether a session is running a turn right now.
  Running(session: String)
  /// Read only the requested session window on linked machines.
  SearchPeers(machine: Option(String), search: json.Json)
  /// The models a child of `session` may run on.
  Models(session: String, cyber_access: Option(String))
  /// The tiers each of `models`, as `Models` lists them, offers.
  ModelTiers(session: String, models: List(String))
  /// Replace `session`'s kernel with an empty one; `by` names the agent
  /// that asked, None for the user.
  RestartKernel(session: String, by: Option(String))
}

pub type Reply {
  Spawned(member: session_identity.Member)
  Started(info: session_info.Info)
  RunningState(Bool)
  Retrying(RetryStatus)
  Stopped(Bool)
  Closed
  Switched(model: String, pending: Bool)
  PeerSessions(Option(#(Bool, json.Json)))
  AvailableModels(List(String))
  OfferedTiers(List(#(String, List(String))))
  RestartedKernel(report: json.Json)
}

/// The next provider attempt and its scheduled start in Unix milliseconds.
pub type RetryStatus {
  RetryStatus(attempt: Int, error: String, retry_at_ms: Int)
}

/// The coordinator, as the host supplies it. It runs in the caller's process
/// and answers an error, never a crash, when the coordinator is unavailable or
/// fails mid-call.
pub type Control =
  fn(Op) -> Result(Reply, String)

pub type Child {
  Child(
    parent: String,
    name: String,
    task: String,
    model: String,
    effort: Option(String),
    tier: Option(String),
    cwd: String,
    verifier: String,
    visit: Option(String),
    cyber_access: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

pub type Peer {
  Peer(
    caller: String,
    task: String,
    name: String,
    model: String,
    cwd: String,
    role: String,
    effort: Option(String),
    tier: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

/// Ask the coordinator to create and start a named child with its task and
/// optional model settings. Return its family membership, or the coordinator
/// error. The coordinator owns family limits and admission.
pub fn spawn(
  control: Control,
  child: Child,
) -> Result(session_identity.Member, String) {
  use reply <- result.try(
    control(Spawn(
      child.parent,
      child.name,
      child.task,
      child.model,
      child.effort,
      child.tier,
      child.cwd,
      child.verifier,
      child.visit,
      child.cyber_access,
      child.prompts,
      child.assistant_name,
    )),
  )
  case reply {
    Spawned(member) -> Ok(member)
    _ -> Error("spawn answered unexpectedly")
  }
}

/// Ask the coordinator to start a peer session on behalf of the caller.
/// Return session metadata, or the coordinator's admission or startup error.
pub fn start(
  control: Control,
  peer: Peer,
) -> Result(session_info.Info, String) {
  use reply <- result.try(
    control(Start(
      peer.caller,
      peer.task,
      peer.name,
      peer.model,
      peer.cwd,
      peer.role,
      peer.effort,
      peer.tier,
      peer.prompts,
      peer.assistant_name,
    )),
  )
  case reply {
    Started(info) -> Ok(info)
    _ -> Error("start answered unexpectedly")
  }
}

/// No directory means the caller should keep the ordinary local listing.
/// The flag says whether the selected window includes this home.
pub fn search_peers(
  control: Control,
  machine: Option(String),
  search: json.Json,
) -> Result(Option(#(Bool, json.Json)), String) {
  use reply <- result.try(control(SearchPeers(machine, search)))
  case reply {
    PeerSessions(directory) -> Ok(directory)
    _ -> Error("agent directory answered unexpectedly")
  }
}

/// Ask which model IDs the session may use under the optional access choice.
/// Transport errors propagate; an unexpected reply returns an empty list.
pub fn models(
  control: Control,
  session: String,
  cyber_access: Option(String),
) -> Result(List(String), String) {
  use reply <- result.map(control(Models(session, cyber_access)))
  case reply {
    AvailableModels(models) -> models
    _ -> []
  }
}

/// The tier ids of those `models` that offer any. A model whose tiers cannot
/// be read is left out; naming a tier for it says why.
pub fn model_tiers(
  control: Control,
  session: String,
  models: List(String),
) -> Result(List(#(String, List(String))), String) {
  use reply <- result.map(control(ModelTiers(session, models)))
  case reply {
    OfferedTiers(offered) -> offered
    _ -> []
  }
}

/// Request a model change on behalf of `caller`. Return the resolved model
/// and whether the change is pending. Coordinator refusals propagate.
pub fn switch(
  control: Control,
  caller: String,
  session: String,
  model: String,
  tier: Option(String),
) -> Result(#(String, Bool), String) {
  use reply <- result.try(control(Switch(caller, session, model, tier)))
  case reply {
    Switched(model, pending) -> Ok(#(model, pending))
    _ -> Error("switch answered unexpectedly")
  }
}

/// Ask the coordinator to close a session. Errors propagate; success means
/// the coordinator accepted the close operation, not deletion of its history.
pub fn close(control: Control, session: String) -> Result(Nil, String) {
  control(Close(session)) |> result.replace(Nil)
}

/// Whether an active turn was stopped, not whether the session was deleted.
pub fn stop(control: Control, session: String) -> Result(Bool, String) {
  use reply <- result.map(control(Stop(session)))
  case reply {
    Stopped(running) -> running
    _ -> False
  }
}

/// A last-known observation. A failed coordinator lookup reports not running.
pub fn running(control: Control, session: String) -> Bool {
  activity(control, session).0
}

/// Read both fields in one call so the retry belongs to the observed turn.
pub fn activity(
  control: Control,
  session: String,
) -> #(Bool, Option(RetryStatus)) {
  case control(Running(session)) {
    Ok(RunningState(running)) -> #(running, option.None)
    Ok(Retrying(status)) -> #(True, option.Some(status))
    _ -> #(False, option.None)
  }
}

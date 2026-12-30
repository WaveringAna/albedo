//// The host capabilities an extension may use. A capability is a field of a
//// context the host hands an extension that carries authority beyond the
//// extension's own session data: posting to sessions, controlling them,
//// reaching other daemons, or calling other extensions' providers. An
//// extension declares the capabilities it uses in the `uses` field of its
//// `extension.Extension`, written as a constant in its directory, and the
//// host passes a denying stand-in for every one it does not declare
//// (robot-docs/extensions.md, "Extension capabilities").
////
//// Plain data, such as the session ID, the workspace, the daemon home, and
//// the storage handle, is not a capability. The host always passes it.

import albedo_env/log
import albedo_process/memo
import gleam/dynamic/decode
import gleam/list

/// A capability. `fields` lists the context fields that carry each one, and
/// `functions` the SDK functions that grant its authority to a caller that
/// holds only a store.
pub type Capability {
  /// `inbox` on `Setup`, `Startup`, `Daemon`, `host.Context`, and the
  /// transfer `Activation`: post input to any session.
  Inbox
  /// `letters` on `Preparation` and `host.Context`, and
  /// `host.Context.send_mail`: read agents' open requests and send letters.
  Mail
  /// `control` on `Daemon` and `host.Context`: spawn, start, stop, switch,
  /// and close sessions through the coordinator.
  SessionControl
  /// `session_state` on `Daemon` and `host.Context`: run state operations on
  /// a session through its actor.
  SessionState
  /// `Daemon.sessions`: list every session's metadata. `Daemon.linked_summaries`:
  /// what a session's active extensions tell it about workspaces that joined
  /// its link group.
  Sessions
  /// No context field: the `session_functions`, which read a session's
  /// stored history by its ID, read a session other than the one their
  /// handle is bound to.
  History
  /// No context field: the `session_functions` that read or file the
  /// letters in a session's inbox, or withdraw them, reach a session other
  /// than the one their handle is bound to. It grants no transcript, as
  /// `History` grants no letters.
  Correspondence
  /// `host.Context.correspondents`, `host.Context.ask_moved`, and
  /// `Daemon.tell_refused` and `Daemon.moved_host`: find and reach sessions on
  /// other daemons, and answer for sessions that moved there.
  Remote
  /// `intake_port` on daemon, preparation, route and command contexts, and the transfer
  /// `BindingsContext.intake_url`: the webhook intake listener's address.
  Intake
  /// `hosts` on `Daemon` and `Preparation`: probe the hosts workspaces live
  /// on over ssh, check folders there, and resolve workspaces on them
  /// (`sdk/hosts`). Distinct from `Remote`, which reaches other daemons'
  /// sessions.
  Hosts
  /// `host.Context.read_shell_output`: the session's captured user-command
  /// output.
  ShellOutput
  /// `Daemon.upstream`: resolve a saved profile's upstream and send requests
  /// on it.
  Upstream
  /// `Daemon.local_agents`: start a profile's local agent for a relay and
  /// drive its conversation.
  LocalAgents
  /// `Daemon.models`, `Daemon.efforts`, `Daemon.model_info`, and
  /// `Daemon.chats`: the catalogs' model ids, a profile's reasoning efforts,
  /// what the catalogs know of its model, and whether it can run a session.
  Models
  /// `searches`, `finders` and `imagegens` on `host.Context`, and `searches` and
  /// `finders` on `Daemon`: other extensions' providers.
  Providers
  /// `worktrees` on `host.Context`, `Preparation`, and `Daemon`: create, find,
  /// and remove worktrees through the host's service over a session's enabled
  /// providers (`sdk/worktree.Worktrees`). A worktree names the session that
  /// works in it, so the field needs `Sessions` too.
  Worktrees
  /// `invalidate` on `Startup`, `Daemon`, `host.Context`, and
  /// `command.Invocation`: announce changes to clients.
  Invalidate
  /// `Preparation.editor_overlay`: resolve the session's editor MCP overlay;
  /// `Startup.editor_servers`: read any session's editor MCP servers, which
  /// also needs `Sessions`.
  EditorOverlay
  /// `selection` on `command.Invocation` and `Startup`: read which
  /// extensions sessions run by default, and read and change the models
  /// whose context cap is raised for every session (`sdk/selection`).
  Selection
  /// `Daemon.kernel_jobs`: read a session's job book and pages of its jobs'
  /// output, live or saved (`sdk/kernel.Jobs`).
  KernelJobs
  /// `extension.Startup.kernel_events`: post an unsolicited event frame to a
  /// session's attached kernel (`sdk/kernel.Events`). It reaches any session's
  /// kernel, so it needs `Sessions` too.
  KernelEvents
  /// `host.Context.kernel_resources`: read where every session's kernel and
  /// job processes run (`sdk/kernel.Resources`). It answers other sessions'
  /// IDs, which also needs `Sessions`.
  KernelResources
  CellMedia
}

/// Each context field that carries a capability: the context, written as
/// the module and type an extension names it by, the field, and the
/// capability. Every field not listed is plain data. The host gate in
/// `sdk/extension` denies exactly these fields, which
/// `composition/extension_capability_test` checks, and the
/// `albedo_extension_capability` lint rule reads this constant from source.
pub const fields = [
  #("host.Context", "inbox", Inbox),
  #("host.Context", "letters", Mail),
  #("host.Context", "send_mail", Mail),
  #("host.Context", "control", SessionControl),
  #("host.Context", "session_state", SessionState),
  #("host.Context", "correspondents", Remote),
  #("host.Context", "ask_moved", Remote),
  #("host.Context", "read_shell_output", ShellOutput),
  #("host.Context", "stage_media", CellMedia),
  #("host.Context", "searches", Providers),
  #("host.Context", "finders", Providers),
  #("host.Context", "imagegens", Providers),
  #("host.Context", "worktrees", Worktrees),
  // A worktree names the session that works in it.
  #("host.Context", "worktrees", Sessions),
  #("host.Context", "kernel_resources", KernelResources),
  // `recorded` answers every session's kernels, so it also needs Sessions.
  #("host.Context", "kernel_resources", Sessions),
  #("host.Context", "peers", Providers),
  #("host.Context", "invalidate", Invalidate),
  #("host.Context", "intake_port", Intake),
  #("extension.Daemon", "inbox", Inbox),
  #("extension.Daemon", "upstream", Upstream),
  #("extension.Daemon", "local_agents", LocalAgents),
  #("extension.Daemon", "models", Models),
  #("extension.Daemon", "efforts", Models),
  #("extension.Daemon", "model_info", Models),
  #("extension.Daemon", "chats", Models),
  #("extension.Daemon", "sessions", Sessions),
  #("extension.Daemon", "linked_summaries", Sessions),
  #("extension.Daemon", "searches", Providers),
  #("extension.Daemon", "finders", Providers),
  #("extension.Daemon", "invalidate", Invalidate),
  #("extension.Daemon", "tell_refused", Remote),
  #("extension.Daemon", "moved_host", Remote),
  #("extension.Daemon", "session_state", SessionState),
  #("extension.Daemon", "control", SessionControl),
  #("extension.Daemon", "intake_port", Intake),
  #("extension.Daemon", "kernel_jobs", KernelJobs),
  #("extension.Daemon", "hosts", Hosts),
  #("extension.Daemon", "worktrees", Worktrees),
  #("extension.Daemon", "worktrees", Sessions),
  #("extension.Preparation", "letters", Mail),
  #("extension.Preparation", "editor_overlay", EditorOverlay),
  #("extension.Preparation", "intake_port", Intake),
  #("extension.Preparation", "hosts", Hosts),
  #("extension.Preparation", "worktrees", Worktrees),
  #("extension.Preparation", "worktrees", Sessions),
  #("extension.Startup", "inbox", Inbox),
  #("extension.Startup", "invalidate", Invalidate),
  #("extension.Startup", "selection", Selection),
  #("extension.Startup", "peers", Providers),
  #("extension.Startup", "kernel_events", KernelEvents),
  // `post` names any session's kernel, whose actor answers for it.
  #("extension.Startup", "kernel_events", Sessions),
  #("extension.Startup", "editor_servers", EditorOverlay),
  // It reads any session's overlay.
  #("extension.Startup", "editor_servers", Sessions),
  #("extension.Setup", "inbox", Inbox),
  #("transfer.BindingsContext", "intake_url", Intake),
  #("transfer.Activation", "inbox", Inbox),
  #("command.Invocation", "selection", Selection),
  #("command.Invocation", "invalidate", Invalidate),
  #("command.Invocation", "intake_port", Intake),
]

/// SDK functions that take only a storage handle yet act beyond the
/// caller's own data: the module, the function, and the capability whose
/// authority they grant. Each one asks `storage.permit` first, which refuses
/// a handle whose extension does not declare the capability, and the
/// `albedo_extension_capability` lint rule counts a call as a read of the
/// capability; a function listed more than once needs every capability
/// listed for it. Every function that answers the ID of a session other than
/// one its caller passed in is listed under `Sessions`: a listing, a name
/// resolved to an ID, a parent or initiator, or the session a worktree
/// records. A function that takes a session ID and answers only that
/// session's own data, such as its transcript, role, or closed state, is
/// plain, so finding another session's ID takes one of these.
pub const functions = [
  #("albedo_sdk/history", "sessions", Sessions),
  #("albedo_sdk/search", "candidates", Sessions),
  #("albedo_sdk/selection", "grant_in", Selection),
  #("albedo_sdk/selection", "acquire_grant_in", Selection),
  #("albedo_sdk/selection", "with_effective_default", Selection),
  #("albedo_sdk/selection", "effective_grant_in", Selection),
  #("albedo_sdk/selection", "acquire_effective_grant_in", Selection),
  #("albedo_sdk/selection", "session_allows_in", Selection),
  #("albedo_sdk/selection", "default_in", Selection),
  #("albedo_sdk/selection", "session_enabled", Selection),
  #("albedo_sdk/selection", "session_enabled_in", Selection),
  #("albedo_sdk/selection", "deliverable", Selection),
  #("albedo_sdk/selection", "deliverable_in", Selection),
  #("albedo_sdk/search", "candidates", History),
  #("albedo_sdk/family", "children", Sessions),
  #("albedo_sdk/family", "get", Sessions),
  #("albedo_sdk/family", "started_by", Sessions),
  #("albedo_sdk/family", "resolve", Sessions),
  #("albedo_sdk/family", "locate", Sessions),
  #("albedo_sdk/family", "remote", Sessions),
  // Core's worktree service, which extensions call through the `worktrees`
  // capability's record with their own handle.
  #("albedo/workspace/worktree", "get", Sessions),
  #("albedo/workspace/worktree", "for_session", Sessions),
  #("albedo/workspace/worktree", "for_sessions", Sessions),
  #("albedo/workspace/worktree", "for_workspace", Sessions),
  #("albedo/workspace/worktree", "list", Sessions),
  #("albedo/workspace/worktree", "remove", Sessions),
  #("albedo/workspace/worktree", "running_occupant", Sessions),
  #("albedo/kernel/resources", "recorded_kernels", Sessions),
  #("albedo_sdk/sessions", "find", Sessions),
  #("albedo_sdk/sessions", "all", Sessions),
  #("albedo_sdk/sessions", "occupied", Sessions),
  #("albedo_sdk/sessions", "counts_by_cwd", Sessions),
  #("albedo_sdk/sessions", "in_origins", Sessions),
  #("albedo_sdk/mail", "requested", Mail),
  #("albedo_sdk/mail", "requested", Sessions),
  #("albedo_sdk/mail", "open_counts", Mail),
  #("albedo_sdk/mail", "statuses_in", Inbox),
  #("albedo_sdk/mail", "queued_in", Inbox),
  #("albedo_sdk/mail", "undelivered_in", Inbox),
  #("albedo_sdk/mail", "delivered_in", Inbox),
  #("albedo_sdk/mail", "file_in", Inbox),
  #("albedo_sdk/family", "set_role", SessionControl),
  #("albedo_sdk/family", "set_verifier", SessionControl),
  #("albedo_sdk/images", "reader", History),
  #("albedo_sdk/history", "read_input", History),
]

/// SDK functions that take a session ID, or a value that names one, and
/// read that session's stored history: its metadata, transcript, uploads,
/// request history, and kernel journal. Each one asks
/// `storage.permit_session` first, which lets a handle read the session
/// the host bound it to and refuses another session's unless the handle's
/// extension declares the capability listed. A host handle may read any
/// session. The `albedo_extension_capability` lint rule counts a call as a
/// read of the capability, but flags a missing declaration only where the
/// handle comes from a context that carries no session, since it cannot
/// tell which session a variable names. Family facts, such as a role or a
/// name, are not listed; `images.reader` and `history.read_input` are in
/// `functions` and require `History` across sessions, while `images.bytes`
/// stays here and works on session-authorized `StoredData.read` closures or
/// with `History`. One entry
/// reads no history: `sessions.describe` answers a session's workspace,
/// which every `Sessions` listing shows, so it is listed under `Sessions`.
/// The `sdk/mail` reads of letters in the inbox, and `file_in`, which files
/// them, check the rule for each session whose letters they reach: the
/// recipients they name, or of the letters they find. Another session's
/// letters need `Correspondence`, besides the capability `functions` lists
/// for them. So do the fields of the `input.Inbox` and `mail.Letters` the
/// host hands extensions that reach one session's letters, named by their
/// field: `daemon/mail` checks them.
pub const session_functions = [
  #("albedo_sdk/selection", "grant_in", Sessions),
  #("albedo_sdk/selection", "acquire_grant_in", Sessions),
  #("albedo_sdk/selection", "effective_grant_in", Sessions),
  #("albedo_sdk/selection", "acquire_effective_grant_in", Sessions),
  #("albedo_sdk/selection", "session_allows_in", Sessions),
  #("albedo_sdk/session_prompts", "read_metadata_for", Sessions),
  #("albedo_sdk/session_prompts", "read_for", Sessions),
  #("albedo_sdk/session_prompts", "read_assistant_name_for", Sessions),
  #("albedo_sdk/history", "get", History),
  #("albedo_sdk/history", "in_snapshot", History),
  #("albedo_sdk/history", "find", History),
  #("albedo_sdk/history", "acp_marker", History),
  #("albedo_sdk/history", "snapshot", History),
  #("albedo_sdk/history", "source_stats", History),
  #("albedo_sdk/history", "latest_user_seq", History),
  #("albedo_sdk/history", "rows_before", History),
  #("albedo_sdk/history", "fold_sources", History),
  #("albedo_sdk/history", "conversation_page", History),
  #("albedo_sdk/history", "uploaded_image", History),
  #("albedo_sdk/history", "seqs", History),
  #("albedo_sdk/history", "seqs_in", History),
  #("albedo_sdk/history", "spans", History),
  #("albedo_sdk/history", "context_use", History),
  #("albedo_sdk/search", "newest", History),
  #("albedo_sdk/search", "page", History),
  #("albedo_sdk/search", "page_without", History),
  #("albedo_sdk/search", "running_call", History),
  #("albedo_sdk/search", "passages", History),
  #("albedo_sdk/search", "walk", History),
  #("albedo_sdk/search", "last_row", History),
  #("albedo_sdk/search", "transcript_grep", History),
  #("albedo_sdk/tool", "transcript_read", History),
  #("albedo_sdk/tool", "source_page", History),
  #("albedo_sdk/request_history", "last_turn", History),
  #("albedo_sdk/request_history", "outputs", History),
  #("albedo_sdk/trace_source", "capture", History),
  #("albedo_sdk/trace_source", "collect", History),
  #("albedo_sdk/images", "bytes", History),
  #("albedo/kernel/journal", "get", History),
  #("albedo/kernel/journal", "find_call", History),
  #("albedo/kernel/journal", "draft", History),
  #("albedo/kernel/journal", "prepare", History),
  #("albedo/kernel/journal", "unfinished", History),
  #("albedo/kernel/journal", "recent", History),
  #("albedo/kernel/journal", "trace", History),
  #("albedo/kernel/journal", "saved_trace", History),
  #("albedo_sdk/mail", "statuses_in", Correspondence),
  #("albedo_sdk/mail", "queued_in", Correspondence),
  #("albedo_sdk/mail", "undelivered_in", Correspondence),
  #("albedo_sdk/mail", "delivered_in", Correspondence),
  #("albedo_sdk/mail", "file_in", Correspondence),
  #("albedo_sdk/mail", "requested", Correspondence),
  #("albedo_sdk/mail", "open_counts", Correspondence),
  // Fields of `input.Inbox` and `mail.Letters`, which the host builds.
  #("albedo_sdk/input", "withdraw", Correspondence),
  #("albedo_sdk/input", "waiting", Correspondence),
  #("albedo_sdk/mail", "owed_requesters", Correspondence),
  #("albedo_sdk/mail", "owes_reply", Correspondence),
  #("albedo_sdk/mail", "crossed", Correspondence),
  #("albedo_sdk/mail", "open_json", Correspondence),
  // `command.StateOp`s, by constructor, that need a capability on a session
  // other than the bound one, as `command.other_session_needs` decides for
  // every operation: its queue of letters, and its context, kernel, and
  // jobs, whose answers carry what it ran and its output.
  #("albedo_sdk/command", "QueueRead", Correspondence),
  #("albedo_sdk/command", "QueueDrop", Correspondence),
  #("albedo_sdk/command", "QueueArrange", Correspondence),
  #("albedo_sdk/command", "ContextSummary", History),
  #("albedo_sdk/command", "ContextPage", History),
  #("albedo_sdk/command", "Shake", History),
  #("albedo_sdk/command", "KernelJobs", History),
  #("albedo_sdk/command", "KernelRead", History),
  #("albedo_sdk/command", "KernelEnsure", History),
  // A session's workspace: every `Sessions` listing shows it already.
  #("albedo_sdk/sessions", "describe", Sessions),
  #("albedo_sdk/sessions", "agent_snapshots", Sessions),
]

/// The capabilities `functions` lists for `function` of `module`, all of
/// which a caller needs. Empty when the list does not name it.
pub fn of_function(module: String, function: String) -> List(Capability) {
  list.filter_map(functions, fn(entry) {
    case entry {
      #(listed, name, wanted) if listed == module && name == function ->
        Ok(wanted)
      _ -> Error(Nil)
    }
  })
}

/// The capabilities `session_functions` lists for some `command.StateOp`:
/// an extension that declares all of them runs every operation on any
/// session, so the host passes its `Daemon.session_state` unchanged.
pub fn state_operations() -> List(Capability) {
  list.filter_map(session_functions, fn(entry) {
    case entry.0 == "albedo_sdk/command" {
      True -> Ok(entry.2)
      False -> Error(Nil)
    }
  })
  |> list.unique
}

/// The capability `session_functions` lists for `function` of `module`.
pub fn of_session_function(
  module: String,
  function: String,
) -> Result(Capability, Nil) {
  find(session_functions, module, function)
}

fn find(
  table: List(#(String, String, Capability)),
  module: String,
  function: String,
) -> Result(Capability, Nil) {
  list.find_map(table, fn(entry) {
    case entry {
      #(listed, name, wanted) if listed == module && name == function ->
        Ok(wanted)
      _ -> Error(Nil)
    }
  })
}

/// The capability's name in messages and documentation.
pub fn name(capability: Capability) -> String {
  case capability {
    Inbox -> "inbox"
    Mail -> "mail"
    SessionControl -> "session_control"
    SessionState -> "session_state"
    Sessions -> "sessions"
    History -> "history"
    Correspondence -> "correspondence"
    Remote -> "remote"
    Hosts -> "hosts"
    Intake -> "intake"
    ShellOutput -> "shell_output"
    CellMedia -> "cell_media"
    Upstream -> "upstream"
    LocalAgents -> "local_agents"
    Models -> "models"
    Providers -> "providers"
    Worktrees -> "worktrees"
    Invalidate -> "invalidate"
    EditorOverlay -> "editor_overlay"
    Selection -> "selection"
    KernelJobs -> "kernel_jobs"
    KernelResources -> "kernel_resources"
    KernelEvents -> "kernel_events"
  }
}

/// How long a logged denial stays quiet for the same extension and
/// capability.
const quiet_ms = 3_600_000

/// The error a denied capability's operation answers for `extension`. The
/// first denial of each extension and capability within an hour is logged
/// as a warning.
pub fn refusal(extension: String, capability: Capability) -> String {
  let message = extension <> " does not declare " <> name(capability)
  let key = extension <> "/" <> name(capability)
  case memo.get(logged(), key) {
    Ok(_) -> Nil
    Error(Nil) -> {
      memo.put_for(logged(), key, True, for: quiet_ms)
      log.warning(
        "extension "
        <> message
        <> " in its `uses`; the host denied the call (robot-docs/extensions.md)",
      )
    }
  }
  message
}

fn logged() -> memo.Memo(Bool) {
  memo.new("albedo_sdk/capability/denials", decode.bool)
}

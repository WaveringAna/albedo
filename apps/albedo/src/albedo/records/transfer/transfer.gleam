//// The daemon's own durable session state, declared for session transfer.
////
//// Every table the daemon core creates appears here once, as a row set a
//// transfer carries or as an exclusion with its reason, except the kernel's,
//// which `kernel/transfer` declares. Extensions declare their own tables
//// through `extension.TransferPlugin`.

import albedo/generated/sql/records/transfer/transfer_sql
import albedo/kernel/execution/state_file
import albedo/kernel/transfer as kernel_transfer
import albedo/records/transfer/transfer_files
import albedo_sdk/extension
import albedo_sdk/transfer.{RowId, Shift, Transcript}
import gleam/bool
import gleam/list
import gleam/result
import gleam/string

/// The core's declarations, the kernel's, then each installed extension's.
pub fn adapters(
  installed: List(extension.Extension),
) -> List(transfer.Adapter) {
  [adapter(), kernel_transfer.adapter(), ..extension.transfers(installed)]
}

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "core",
      [
        transfer.Table("sessions", 1, transfer_sql.id_scope),
        // Before `transcript`, whose insert trigger adds the rows it already has.
        transfer.Table("session_profiles", 1, transfer.session_scope),
        transfer.Table("transcript", 1, transfer.session_scope),
        transfer.Table("transcript_calls", 1, transfer.session_scope),
        transfer.Table("transcript_traces", 1, transfer.session_scope),
        transfer.Table("transcript_quarantine", 1, transfer.session_scope),
        transfer.Table("session_profile_renames", 1, transfer.session_scope),
        transfer.Table("session_prompts", 1, transfer.session_scope),
        transfer.Table("session_side_questions", 1, transfer.session_scope),
        transfer.Table("session_creation", 1, transfer_sql.session_id_scope),
        transfer.Table("session_personas", 1, transfer.session_scope),
        transfer.Table("session_selection", 1, transfer.session_scope),
        transfer.Table("session_visits", 1, transfer_sql.session_id_scope),
        transfer.Table("session_extensions", 1, transfer.session_scope),
        transfer.Table("operations", 1, transfer_sql.target_scope),
        transfer.Table("pending_inputs", 1, transfer.session_scope),
        transfer.Table("submission_events", 1, transfer.session_scope),
        transfer.Table("continuation_markers", 1, transfer.session_scope),
        transfer.Table("input_turns", 1, transfer.session_scope),
        transfer.Table("provider_requests", 1, transfer.session_scope),
        transfer.Table("shell_commands", 1, transfer.session_scope),
        transfer.Table("shell_command_output", 1, transfer.session_scope),
        // A root that is another session's child moves as a root: its parent
        // stays behind.
        transfer.Table("session_family", 1, transfer_sql.family_scope),
        // Letters the sessions received; a sender left behind becomes NULL on
        // import, as `mail.sender` does when its session is deleted.
        transfer.Table("mail", 1, transfer_sql.recipient_scope),
        transfer.Table("images", 1, transfer_sql.image_scope),
      ],
      [
        transfer.Excluded(
          "session_effective_extension_grants",
          "effective delivery grants belong to the daemon that observed the selection",
        ),
        transfer.Excluded(
          "session_extension_grants",
          "explicit selections acquire fresh delivery grants on each daemon",
        ),
        transfer.Excluded(
          "extension_defaults",
          "the daemon's global extension defaults, which each daemon publishes from its own settings",
        ),
        transfer.Excluded(
          "migrations",
          "daemon-wide markers of upgrades this home applied",
        ),
        transfer.Excluded(
          "image_thumbnails",
          "derived thumbnail variants rebuilt on demand from images",
        ),
        transfer.Excluded(
          "image_copies",
          "derived copies of clips sent to models, made again on demand",
        ),
        transfer.Excluded(
          "breaking_migrations",
          "upgrades this home ran that older daemons cannot read; the target records its own",
        ),
        transfer.Excluded(
          "quota_sample",
          "account quota readings belong to the daemon, not a session",
        ),
        transfer.Excluded(
          "usage_hours",
          "usage belongs to the daemon that made the calls",
        ),
        transfer.Excluded(
          "stats_hours",
          "activity counts belong to the daemon where the work was done",
        ),
        transfer.Excluded(
          "stats_backfill",
          "how far this daemon has counted its own history into stats_hours",
        ),
        transfer.Excluded(
          "wrapped_snapshots",
          "a yearly recap computed from this daemon's own counts",
        ),
        transfer.Excluded(
          "wrapped_seen",
          "whether this daemon's yearly recap was shown",
        ),
        transfer.Excluded(
          "transcript_bodies",
          "shared payloads travel inline in the transcript",
        ),
        transfer.Excluded(
          "replay_expiry",
          "the target checks the age of the rows it receives",
        ),
        transfer.Excluded(
          "transcript_links",
          "the transcript row from which this daemon records first_sent_by; the target keeps its own",
        ),
        transfer.Excluded(
          "transcript_rewrites",
          "rewrite revisions invalidate this daemon's cached transcript prefixes",
        ),
        transfer.Excluded(
          "transcript_text_pending",
          "rows waiting for this home's text index; the target's triggers queue the rows it receives",
        ),
        transfer.Excluded(
          "session_preferences_import",
          "a one-time marker of this home's preference import",
        ),
        transfer.Excluded("transfers", "this daemon's own transfer receipts"),
        transfer.Excluded(
          "agent_conversations",
          "an external agent keeps its conversation on the machine it ran on; the target opens a new one from the transcript",
        ),
        transfer.Excluded(
          "mail_outbox",
          "letters waiting for or sent to another daemon; a later move starts fresh",
        ),
        transfer.Excluded(
          "mail_peers",
          "this daemon's reachability of the daemons it forwards letters to",
        ),
        transfer.Excluded(
          "mail_stops",
          "why a stopped child stopped; its letter says so in words, so a moved letter reads as a plain unreviewed answer",
        ),
        transfer.Excluded(
          "mail_remote",
          "where a sender on another daemon lives, for letters admitted here",
        ),
        transfer.Excluded(
          "family_remote",
          "relatives on another daemon, recorded here when a move arrived",
        ),
        transfer.Excluded(
          "moves",
          "a move's driver ledger stays with the daemon that drove it",
        ),
        transfer.Excluded(
          "move_occurrences",
          "what a moving session ran here, reported to the target at finish",
        ),
        transfer.Excluded(
          "transfer_occurrences",
          "what another daemon delivered before a move, for this daemon to skip",
        ),
      ],
    ),
    files:,
    shifts: shifts(),
    shared: ["images"],
    workspaces: [#("sessions", "cwd"), #("sessions", "desired_workspace")],
    install:,
  )
}

/// Every core column holding a transcript position or a row id of its own.
/// `sessions.input_order` and `operations.acceptance_order` count per
/// session; `prepared_head`, `session_prompts.head` and
/// `provider_requests.replaced` count inputs, not positions.
fn shifts() -> List(transfer.Shift) {
  [
    Shift("transcript", "seq", Transcript),
    Shift("session_personas", "seq", Transcript),
    Shift("transcript", "produced_by", RowId("provider_requests")),
    Shift("transcript", "first_sent_by", RowId("provider_requests")),
    Shift("transcript_calls", "seq", Transcript),
    Shift("transcript_quarantine", "seq", Transcript),
    Shift("submission_events", "seq", Transcript),
    Shift("continuation_markers", "seq", Transcript),
    Shift("session_side_questions", "checkpoint", Transcript),
    Shift("operations", "committed_seq", Transcript),
    Shift("pending_inputs", "seq", RowId("pending_inputs")),
    Shift("shell_commands", "history_seq", Transcript),
    Shift("session_profile_renames", "through_seq", Transcript),
    Shift("provider_requests", "id", RowId("provider_requests")),
    Shift("provider_requests", "seq", Transcript),
  ]
}

/// Each session's saved attachments, shell captures and kernel state.
/// The namespace is best effort: a target that cannot restore it starts fresh.
fn files(scope: transfer.Scope) -> Result(List(transfer.File), String) {
  list.try_map(scope.sessions, fn(session) {
    let state = "kernels/" <> session <> ".state"
    use attachments <- result.try(directory_files(
      scope.home,
      "pastes/" <> session,
      "",
    ))
    use captures <- result.try(directory_files(
      scope.home,
      "shell-output/" <> session,
      "",
    ))
    use originals <- result.try(directory_files(
      scope.home,
      state_file.originals(state),
      ".state",
    ))
    let kernel = case transfer_files.is_regular(scope.home <> "/" <> state) {
      True -> [transfer.OnDisk(state, scope.home <> "/" <> state)]
      False -> []
    }
    Ok(list.flatten([attachments, captures, kernel, originals]))
  })
  |> result.map(list.flatten)
}

fn directory_files(
  home: String,
  folder: String,
  suffix: String,
) -> Result(List(transfer.File), String) {
  use names <- result.map(transfer_files.regular_files(home <> "/" <> folder))
  names
  |> list.filter(string.ends_with(_, suffix))
  |> list.map(fn(name) {
    let path = folder <> "/" <> name
    transfer.OnDisk(path, home <> "/" <> path)
  })
}

/// Places attachments, shell captures and state where the target's daemon
/// keeps them; a file already there is kept, so a resumed install repeats
/// nothing. A kernel state that cannot be placed is reported, not fatal.
fn install(
  scope: transfer.Scope,
  _origin: transfer.Origin,
  staged: List(transfer.Staged),
) -> Result(List(String), String) {
  list.try_fold(staged, [], fn(lost, file) {
    use <- bool.guard(
      string.contains(file.name, ".."),
      Error("staged file " <> file.name <> " leaves the daemon home"),
    )
    let target = scope.home <> "/" <> file.name
    case string.starts_with(file.name, "kernels/") {
      True ->
        case transfer_files.install_file(file.path, target) {
          Ok(_) -> Ok(lost)
          Error(_) -> Ok(list.append(lost, ["python namespace"]))
        }
      False ->
        transfer_files.install_file(file.path, target)
        |> result.replace(lost)
    }
  })
}

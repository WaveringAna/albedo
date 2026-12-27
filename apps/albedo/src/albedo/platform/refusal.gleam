//// Why the daemon refuses a request, as a closed set. A producer builds the
//// variant where it decides; `failure` is the one place that gives each its
//// HTTP status, problem code and sentence. Dependency and storage failures
//// that no caller treats specially travel as `Unavailable`.

import albedo_bytes/scalars
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/profiles
import gleam/int
import gleam/result

pub type Refusal {
  /// A resource id already names another intent.
  IdConflict
  /// An input id already names another intent.
  InputConflict
  IdExpired
  IdInvalid
  IdFuture
  /// An ACP session creation resent with another intent.
  CreationConflict
  SessionNotFound
  SessionExists
  SessionDeleted
  DeletionInProgress
  /// A child address that is not 1 to 32 characters of a-z, 0-9, '-' or '_'.
  ChildAddressInvalid(detail: String)
  ChildAddressTaken(name: String)
  /// The family nests no deeper than the saved limit.
  DepthLimit(deepest: Int)
  /// The parent has as many open children as the saved limit allows.
  ChildrenLimit(most: Int)
  /// The model choice is empty, over-long or has a control character.
  ModelMissing
  EffortUnsupported
  SavedEffortUnsupported
  ProviderUnconfigured(profiles.Failure)
  ProviderProfileUnknown
  ModelAmbiguous
  ModelUnavailable(provider: String)
  SideQuestionNotFound
  CheckpointNotFound
  BranchInvalid
  CheckpointIncomplete(detail: String)
  TitleGenerationInProgress
  ActiveOutputUnavailable
  /// An ACP session lost its editor overlay in a restart.
  OverlayReattachRequired
  /// The installed editor overlay needs a reload the editor must request.
  OverlayReloadFailed
  /// The installed editor overlay could not be reloaded right now.
  OverlayReloadUnavailable(detail: String)
  /// The editor MCP overlay update could not be confirmed.
  OverlayUpdateUncertain
  McpOverlayFailed(detail: String)
  McpOverlayConflict(detail: String)
  /// The session's editor supplied no MCP server of that name.
  EditorServerUnknown(name: String)
  /// The editor's MCP server `name` does not sign in through albedo; `why`
  /// says so.
  EditorServerSignsInElsewhere(name: String, why: String)
  AcpOwned
  NotAcpSession
  AttachmentHeld
  AttachmentLost
  WorkspaceMismatch
  ActiveOutputExpired
  ActiveOutputStalled
  SignInUnavailable(detail: String)
  FollowLimit(most: Int)
  SnapshotTooLarge
  SideQuestionInvalid
  SideQuestionConflict
  SideQuestionBusy
  SideQuestionNoContext(detail: String)
  SideQuestionUnanswered
  SideQuestionContinuing
  SideQuestionContinued
  SideQuestionUnavailable
  EntryUnknown
  ContentUnknown(detail: String)
  ContentUnavailable(detail: String)
  CreationUnavailable(detail: String)
  CatalogContinuationChanged
  SessionMoved(detail: String)
  InputResourceConflict
  InputUnknown
  /// A persisted operation rejection replayed from the operations ledger.
  RetainedRejection(status: Int, code: String, detail: String)
  /// A retained rejected operation that has no recorded rejection detail.
  RejectionUnavailable(status: Int)
  ContextSummaryChanged
  ContextSectionUnknown(detail: String)
  ShakeRefused(detail: String)
  RewindSummaryFailed(detail: String)
  KernelRestartFailed(detail: String)
  CompactionUnknown
  ImageInvalid
  AttachmentInvalid(detail: String)
  AttachmentsTooLarge
  AttachmentWorkspaceUnsupported
  ImageRejected(detail: String)
  MediaBudget(detail: String)
  /// never made, expired, or already taken by a message.
  UploadUnknown
  /// untaken uploads across every session share the bound.
  UploadsFull
  UploadUntyped
  MessageEmpty
  InputNotWaiting
  InputNotEditable
  ConfigurationChanged
  FamilyChanged
  DaemonShuttingDown
  AdmissionInterrupted
  SessionHasChildren
  ContextChanged
  CatalogChanged
  HistoryChanged
  SettingsChanged
  /// The session is mid-turn or mid-change; `detail` says which.
  Busy(detail: String)
  PinMoveUnpinned
  PinTargetInvalid
  CandidateUnavailable
  DuplicateCandidatePreference
  SelectionConflict
  SelectionInvalid
  EffortInvalid(reason: String)
  FastUnsupported(reason: String)
  FastUnknown(reason: String)
  TierUnsupported(reason: String)
  TierUnknown(reason: String)
  QueueFull
  ShellCommandConflict
  ShellCommandBusy
  ShellCommandNotFound
  ShellCommandRemoteUnsupported
  InvalidShellCommand
  InvalidShellOutputRange
  /// A workspace path the client sent is not usable.
  WorkspaceInvalid(detail: String)
  /// A workspace request could not be accepted as written.
  WorkspaceUnavailableRequest(detail: String)
  /// A workspace path does not name an existing directory.
  WorkspaceNotFound(detail: String)
  /// A remote workspace probe or gather failed at the gateway.
  WorkspaceGatewayFailed(detail: String)
  /// A workspace could not be checked right now.
  WorkspaceUnavailable(detail: String)
  NotARepository(detail: String)
  NoUpstream(detail: String)
  VcsTimeout(detail: String)
  VcsFailed(detail: String)
  FileNotFound(detail: String)
  FileTooLarge(detail: String)
  FileNotText(location: String)
  /// A move refusal carrying its wire code and detail.
  MoveTransfer(code: String, detail: String)
  /// A transfer refusal carrying its wire code and detail.
  Transfer(code: String, detail: String)
  ProfileUnavailable(detail: String)
  StorageFailed(detail: String)
  StorageError(detail: String)
  MeshBoardConflict
  IrohAuthenticationRequired
  IrohBrowserForbidden
  IrohBrowserNotFound
  IrohPreconditionRequired
  IrohRelayRefused(named: String)
  IrohUnavailable(checked: String)
  /// The pairing addresses changed after the caller read them.
  IrohAddressesChanged
  IrohInvitationForbidden
  /// The caller presented the live code of an invitation that already paired
  /// a different app.
  IrohInvitationUsed
  /// A paired app asked to change the relay with an address change. It has
  /// to move the relay through the staged move instead.
  IrohMoveRequired
  /// Another paired app's relay move is waiting for confirmation.
  IrohMovePending
  /// No relay move waits for that confirmation from that app.
  IrohMoveNotFound
  /// The confirmation did not come through a connection on the new relay.
  IrohMoveUnproven
  /// The helper could not come online on the new relay.
  IrohRelayUnreachable
  DaemonUnavailable(detail: String)
  AuthenticationRequired
  OriginForbidden
  RequestAuthorityInvalid
  PreflightForbidden
  RouteNotFound(detail: String)
  ResourceNotFound
  MethodNotAllowed
  RequestBodyTooLarge
  UnsupportedEncoding
  UnsupportedTransferEncoding
  SettingsUnavailable(detail: String)
  InstanceChanged
  ReloadUnavailable(detail: String)
  Unavailable(detail: String)
}

/// The problem for a storage or dependency failure that carries only text.
pub fn unavailable(detail: String) -> sdk_http_api.Failure {
  failure(Unavailable(detail))
}

/// The sentence a refusal carries, for the places that show a person or a
/// model only text.
pub fn explain(refusal: Refusal) -> String {
  failure(refusal).detail
}

/// A workspace the daemon could not accept.
pub fn workspace(failure: location.Failure) -> Refusal {
  case failure {
    location.Invalid(detail) -> WorkspaceInvalid(detail)
    location.Unavailable(detail) -> WorkspaceUnavailable(detail)
  }
}

/// A storage or dependency failure no caller treats specially.
pub fn storage(result: Result(a, String)) -> Result(a, Refusal) {
  result.map_error(result, Unavailable)
}

/// The problem a refusal becomes on the wire.
pub fn failure(refusal: Refusal) -> sdk_http_api.Failure {
  case refusal {
    IdConflict ->
      sdk_http_api.Failure(
        409,
        "id_conflict",
        "resource identity belongs to another intent",
      )
    InputConflict ->
      sdk_http_api.Failure(
        409,
        "input_conflict",
        "input identity belongs to another intent",
      )
    IdExpired ->
      sdk_http_api.Failure(
        410,
        "identity_expired",
        "resource identity is outside its admission window",
      )
    IdInvalid ->
      sdk_http_api.Failure(
        400,
        "identity_invalid",
        "resource identity must be a current UUIDv7",
      )
    IdFuture ->
      sdk_http_api.Failure(
        400,
        "identity_future",
        "resource identity is beyond the allowed future clock window",
      )
    CreationConflict ->
      sdk_http_api.Failure(
        409,
        "creation_conflict",
        "an ACP session with this identity has another intent",
      )
    SessionNotFound ->
      sdk_http_api.Failure(404, "session_not_found", "session was not found")
    SessionExists ->
      sdk_http_api.Failure(
        412,
        "session_exists",
        "session resource already exists",
      )
    SessionDeleted ->
      sdk_http_api.Failure(
        410,
        "session_deleted",
        "session resource was deleted",
      )
    DeletionInProgress ->
      sdk_http_api.Failure(
        409,
        "deletion_in_progress",
        "session deletion is in progress",
      )
    ChildAddressInvalid(detail) ->
      sdk_http_api.Failure(400, "child_address_invalid", detail)
    ChildAddressTaken(name) ->
      sdk_http_api.Failure(
        409,
        "child_address_conflict",
        scalars.take("a child named '" <> name <> "' already exists", 4096),
      )
    DepthLimit(deepest) ->
      sdk_http_api.Failure(
        503,
        "request_unavailable",
        "agents nest at most "
          <> int.to_string(deepest)
          <> " deep; mail a session by id instead of nesting to reach it",
      )
    ChildrenLimit(most) ->
      sdk_http_api.Failure(
        503,
        "request_unavailable",
        "at most "
          <> int.to_string(most)
          <> " open children; close one you are done with first",
      )
    ModelMissing ->
      sdk_http_api.Failure(400, "model_selection_invalid", "expected a model")
    EffortUnsupported ->
      sdk_http_api.Failure(400, "model_selection_invalid", "unsupported effort")
    SavedEffortUnsupported ->
      sdk_http_api.Failure(
        400,
        "model_selection_invalid",
        "saved profile effort is unsupported by this model",
      )
    ProviderUnconfigured(why) ->
      sdk_http_api.Failure(409, "provider_unconfigured", profiles.explain(why))
    ProviderProfileUnknown ->
      sdk_http_api.Failure(
        400,
        "provider_profile_unknown",
        "provider profile was not found",
      )
    ModelAmbiguous ->
      sdk_http_api.Failure(
        409,
        "model_ambiguous",
        "model is available from multiple providers; use provider/model",
      )
    ModelUnavailable(provider) ->
      sdk_http_api.Failure(
        409,
        "model_unavailable",
        "model is not available from provider " <> provider,
      )
    SideQuestionNotFound ->
      sdk_http_api.Failure(
        404,
        "side_question_not_found",
        "side question not found",
      )
    CheckpointNotFound ->
      sdk_http_api.Failure(404, "checkpoint_not_found", "checkpoint not found")
    BranchInvalid ->
      sdk_http_api.Failure(
        400,
        "checkpoint_invalid",
        "invalid branch checkpoint or session id",
      )
    CheckpointIncomplete(detail) ->
      sdk_http_api.Failure(409, "checkpoint_invalid", detail)
    TitleGenerationInProgress ->
      sdk_http_api.Failure(
        409,
        "title_generation_in_progress",
        "title generation is already running",
      )
    ActiveOutputUnavailable ->
      sdk_http_api.Failure(
        503,
        "active_output_unavailable",
        "unfinished output is unavailable",
      )
    OverlayReattachRequired ->
      sdk_http_api.Failure(
        409,
        "overlay_reattach_required",
        "the editor MCP overlay was lost after a restart; resume from the editor to resupply it",
      )
    OverlayReloadFailed ->
      sdk_http_api.Failure(
        409,
        "overlay_installed_reload_failed",
        "the installed editor MCP overlay requires a reload; resume from the editor to retry",
      )
    OverlayReloadUnavailable(detail) ->
      sdk_http_api.Failure(503, "overlay_installed_reload_failed", detail)
    OverlayUpdateUncertain ->
      sdk_http_api.Failure(
        503,
        "overlay_update_uncertain",
        "Albedo could not confirm the editor MCP server update. It may still complete.",
      )
    McpOverlayFailed(detail) ->
      sdk_http_api.Failure(409, "mcp_overlay_failed", detail)
    McpOverlayConflict(detail) ->
      sdk_http_api.Failure(409, "mcp_overlay_conflict", detail)
    EditorServerUnknown(name) ->
      sdk_http_api.Failure(
        404,
        "editor_mcp_server_unknown",
        "the editor supplied no MCP server named "
          <> scalars.take(name, 64)
          <> " to this session",
      )
    EditorServerSignsInElsewhere(name, why) ->
      sdk_http_api.Failure(
        409,
        "editor_mcp_server_no_sign_in",
        "MCP server "
          <> scalars.take(name, 64)
          <> " does not sign in here: "
          <> why,
      )
    AcpOwned ->
      sdk_http_api.Failure(
        409,
        "acp_owned",
        "an editor owns this session over ACP; it can be read, stopped, or deleted here",
      )
    NotAcpSession ->
      sdk_http_api.Failure(
        409,
        "not_acp_session",
        "this session was not created over ACP",
      )
    AttachmentHeld ->
      sdk_http_api.Failure(
        409,
        "attachment_held",
        "another connection holds this session's attachment",
      )
    AttachmentLost ->
      sdk_http_api.Failure(
        409,
        "attachment_lost",
        "this connection no longer holds the session's attachment",
      )
    WorkspaceMismatch ->
      sdk_http_api.Failure(
        409,
        "workspace_mismatch",
        "the workspace is not this session's workspace",
      )
    ActiveOutputExpired ->
      sdk_http_api.Failure(
        410,
        "active_output_expired",
        "refresh the session snapshot",
      )
    ActiveOutputStalled ->
      sdk_http_api.Failure(
        503,
        "active_output_unavailable",
        "unfinished output read made no progress",
      )
    SignInUnavailable(detail) ->
      sdk_http_api.Failure(409, "sign_in_unavailable", detail)
    FollowLimit(most) ->
      sdk_http_api.Failure(
        429,
        "follow_limit",
        "socket follow limit is " <> int.to_string(most),
      )
    SnapshotTooLarge ->
      sdk_http_api.Failure(
        503,
        "snapshot_too_large",
        "captured session exceeds the response budget",
      )
    SideQuestionInvalid ->
      sdk_http_api.Failure(
        400,
        "invalid_side_question",
        "question must contain 1 to 16384 UTF-8 bytes and no NUL",
      )
    SideQuestionConflict ->
      sdk_http_api.Failure(
        409,
        "side_question_conflict",
        "question identity has different intent",
      )
    SideQuestionBusy ->
      sdk_http_api.Failure(
        409,
        "side_question_busy",
        "a side question is already running",
      )
    SideQuestionNoContext(detail) ->
      sdk_http_api.Failure(409, "side_question_no_context", detail)
    SideQuestionUnanswered ->
      sdk_http_api.Failure(
        409,
        "side_question_unanswered",
        "side question has no answer",
      )
    SideQuestionContinuing ->
      sdk_http_api.Failure(
        409,
        "side_question_continuing",
        "continuation creation is in progress",
      )
    SideQuestionContinued ->
      sdk_http_api.Failure(
        409,
        "side_question_continued",
        "open the continuation session",
      )
    SideQuestionUnavailable ->
      sdk_http_api.Failure(
        503,
        "side_question_unavailable",
        "session did not answer",
      )
    EntryUnknown ->
      sdk_http_api.Failure(404, "entry_unknown", "history entry was not found")
    ContentUnknown(detail) ->
      sdk_http_api.Failure(404, "content_unknown", detail)
    ContentUnavailable(detail) ->
      sdk_http_api.Failure(503, "content_unavailable", detail)
    CreationUnavailable(detail) ->
      sdk_http_api.Failure(503, "creation_unavailable", detail)
    CatalogContinuationChanged ->
      sdk_http_api.Failure(
        409,
        "catalog_changed",
        "catalog continuation belongs to an earlier observation",
      )
    SessionMoved(detail) -> sdk_http_api.Failure(409, "session_moved", detail)
    InputResourceConflict ->
      sdk_http_api.Failure(
        409,
        "input_conflict",
        "identity belongs to another resource",
      )
    InputUnknown ->
      sdk_http_api.Failure(404, "input_unknown", "input decision is not known")
    RetainedRejection(status, code, detail) ->
      sdk_http_api.Failure(status, code, detail)
    RejectionUnavailable(status) ->
      sdk_http_api.Failure(
        status,
        "rejection_unavailable",
        "the retained decision has no recorded rejection detail",
      )
    ContextSummaryChanged ->
      sdk_http_api.Failure(
        410,
        "context_changed",
        "prepared context changed; refresh the summary",
      )
    ContextSectionUnknown(detail) ->
      sdk_http_api.Failure(404, "context_section_unknown", detail)
    ShakeRefused(detail) -> sdk_http_api.Failure(409, "shake_refused", detail)
    RewindSummaryFailed(detail) ->
      sdk_http_api.Failure(
        502,
        "rewind_summary_failed",
        scalars.take(detail, 512),
      )
    KernelRestartFailed(detail) ->
      sdk_http_api.Failure(
        503,
        "kernel_restart_failed",
        scalars.take(detail, 512),
      )
    CompactionUnknown ->
      sdk_http_api.Failure(
        404,
        "compaction_unknown",
        "compaction receipt not found",
      )
    ImageInvalid ->
      sdk_http_api.Failure(400, "image_invalid", "image payload is invalid")
    AttachmentInvalid(detail) ->
      sdk_http_api.Failure(400, "attachment_invalid", detail)
    ImageRejected(detail) -> sdk_http_api.Failure(409, "image_rejected", detail)
    MediaBudget(detail) -> sdk_http_api.Failure(409, "media_budget", detail)
    UploadUnknown ->
      sdk_http_api.Failure(
        409,
        "upload_unknown",
        "the upload is unknown, expired or already sent; upload it again",
      )
    UploadsFull ->
      sdk_http_api.Failure(
        429,
        "uploads_full",
        "uploads waiting to be sent hold 256 MiB; send them or wait a day for them to expire",
      )
    UploadUntyped ->
      sdk_http_api.Failure(
        415,
        "unsupported_media_type",
        "an upload needs a Content-Type naming its MIME type",
      )
    AttachmentsTooLarge ->
      sdk_http_api.Failure(
        413,
        "attachments_too_large",
        "attached files exceed 20 MiB",
      )
    AttachmentWorkspaceUnsupported ->
      sdk_http_api.Failure(
        400,
        "attachment_workspace_unsupported",
        "file attachments require a local workspace",
      )
    MessageEmpty ->
      sdk_http_api.Failure(400, "message_empty", "message is empty")
    InputNotWaiting ->
      sdk_http_api.Failure(
        409,
        "input_not_waiting",
        "the session already read this input, or it was cancelled",
      )
    InputNotEditable ->
      sdk_http_api.Failure(
        409,
        "input_not_editable",
        "only a person's typed message can be held or edited",
      )
    ConfigurationChanged ->
      sdk_http_api.Failure(
        412,
        "configuration_changed",
        "observed configuration or family changed",
      )
    FamilyChanged ->
      sdk_http_api.Failure(
        412,
        "family_changed",
        "observed configuration or family changed",
      )
    DaemonShuttingDown ->
      sdk_http_api.Failure(503, "daemon_unavailable", "daemon is unavailable")
    AdmissionInterrupted ->
      sdk_http_api.Failure(
        503,
        "daemon_unavailable",
        "the session stopped before its input was admitted; retry the same input id",
      )
    SessionHasChildren ->
      sdk_http_api.Failure(
        409,
        "session_has_children",
        "leaf deletion requires a session without children",
      )
    ContextChanged ->
      sdk_http_api.Failure(
        410,
        "context_changed",
        "prepared context changed; read a new snapshot",
      )
    CatalogChanged ->
      sdk_http_api.Failure(
        409,
        "catalog_changed",
        "discovery changed; refresh the catalog",
      )
    HistoryChanged ->
      sdk_http_api.Failure(
        409,
        "history_changed",
        "history changed while the summary was written",
      )
    SettingsChanged ->
      sdk_http_api.Failure(
        412,
        "settings_changed",
        "provider settings changed during the edit",
      )
    Busy(detail) -> sdk_http_api.Failure(409, "session_busy", detail)
    PinMoveUnpinned ->
      sdk_http_api.Failure(
        400,
        "pin_move_unpinned",
        "only a pinned session can be moved among the pins",
      )
    PinTargetInvalid ->
      sdk_http_api.Failure(
        409,
        "pin_target_invalid",
        "the session to move before is not pinned",
      )
    CandidateUnavailable ->
      sdk_http_api.Failure(
        409,
        "candidate_unavailable",
        "selected capability is unavailable",
      )
    DuplicateCandidatePreference ->
      sdk_http_api.Failure(
        400,
        "candidate_conflict",
        "duplicate candidate preference",
      )
    SelectionConflict ->
      sdk_http_api.Failure(
        400,
        "selection_conflict",
        "choose one compaction strategy in a selection patch",
      )
    SelectionInvalid ->
      sdk_http_api.Failure(
        400,
        "selection_invalid",
        "selected extensions have incompatible capabilities or unmet dependencies",
      )
    EffortInvalid(reason) -> sdk_http_api.Failure(400, "effort_invalid", reason)
    FastUnsupported(reason) ->
      sdk_http_api.Failure(
        400,
        "fast_unsupported",
        "fast mode unavailable: " <> reason,
      )
    FastUnknown(reason) ->
      sdk_http_api.Failure(
        400,
        "fast_unknown",
        "cannot verify fast mode: " <> reason,
      )
    TierUnsupported(reason) ->
      sdk_http_api.Failure(
        400,
        "tier_unsupported",
        "tier unavailable: " <> reason,
      )
    TierUnknown(reason) ->
      sdk_http_api.Failure(
        400,
        "tier_unknown",
        "cannot verify tier: " <> reason,
      )
    QueueFull ->
      sdk_http_api.Failure(429, "queue_full", "the session's inbox is full")
    ShellCommandConflict ->
      sdk_http_api.Failure(
        409,
        "shell_command_conflict",
        "command identity already has different intent",
      )
    ShellCommandBusy ->
      sdk_http_api.Failure(
        409,
        "shell_command_busy",
        "one command is already running or 32 outcomes await commitment",
      )
    ShellCommandNotFound ->
      sdk_http_api.Failure(
        404,
        "shell_command_not_found",
        "shell command not found",
      )
    ShellCommandRemoteUnsupported ->
      sdk_http_api.Failure(
        409,
        "shell_command_remote_unsupported",
        "human shell commands do not support remote workspaces",
      )
    InvalidShellCommand ->
      sdk_http_api.Failure(
        400,
        "invalid_shell_command",
        "command must contain 1 to 16384 UTF-8 bytes and no NUL",
      )
    InvalidShellOutputRange ->
      sdk_http_api.Failure(
        400,
        "invalid_shell_output_range",
        "offset must be a retained UTF-8 boundary and limit must be 4 to 65536 bytes",
      )
    WorkspaceInvalid(detail) ->
      sdk_http_api.Failure(400, "workspace_invalid", detail)
    WorkspaceUnavailableRequest(detail) ->
      sdk_http_api.Failure(400, "workspace_unavailable", detail)
    WorkspaceNotFound(detail) ->
      sdk_http_api.Failure(404, "workspace_unavailable", detail)
    WorkspaceGatewayFailed(detail) ->
      sdk_http_api.Failure(502, "workspace_unavailable", detail)
    WorkspaceUnavailable(detail) ->
      sdk_http_api.Failure(503, "workspace_unavailable", detail)
    NotARepository(detail) ->
      sdk_http_api.Failure(409, "not_a_repository", detail)
    NoUpstream(detail) -> sdk_http_api.Failure(409, "no_upstream", detail)
    VcsTimeout(detail) -> sdk_http_api.Failure(504, "vcs_timeout", detail)
    VcsFailed(detail) -> sdk_http_api.Failure(502, "vcs_failed", detail)
    FileNotFound(detail) -> sdk_http_api.Failure(404, "file_not_found", detail)
    FileTooLarge(detail) -> sdk_http_api.Failure(413, "file_too_large", detail)
    FileNotText(location) ->
      sdk_http_api.Failure(
        415,
        "file_not_text",
        location <> " is not UTF-8 text",
      )
    MoveTransfer(code, detail) ->
      sdk_http_api.Failure(move_transfer_status(code), code, detail)
    Transfer(code, detail) ->
      sdk_http_api.Failure(transfer_status(code), code, detail)
    ProfileUnavailable(detail) ->
      sdk_http_api.Failure(422, "profile_unavailable", detail)
    StorageFailed(detail) -> sdk_http_api.Failure(503, "storage_failed", detail)
    StorageError(detail) -> sdk_http_api.Failure(500, "storage", detail)
    MeshBoardConflict ->
      sdk_http_api.Failure(
        409,
        "mesh_board_conflict",
        "The mesh, machine or board revision changed. Reload the board before saving.",
      )
    IrohAuthenticationRequired ->
      sdk_http_api.Failure(
        401,
        "authentication_required",
        "companion authentication is required",
      )
    IrohBrowserForbidden ->
      sdk_http_api.Failure(
        403,
        "iroh_browser_forbidden",
        "This app is not paired with this computer, or pairing does not allow that request.",
      )
    IrohBrowserNotFound ->
      sdk_http_api.Failure(
        404,
        "iroh_browser_not_found",
        "No paired app has that ID. Run albedo pair list to see the IDs.",
      )
    IrohPreconditionRequired ->
      sdk_http_api.Failure(
        428,
        "precondition_required",
        "If-Match is required. Read the pairing addresses and send their ETag with the change.",
      )
    IrohRelayRefused(named) ->
      sdk_http_api.Failure(
        400,
        "iroh_relay_refused",
        "The pairing helper cannot use " <> named <> ". Check the host name.",
      )
    IrohUnavailable(checked) ->
      sdk_http_api.Failure(
        503,
        "iroh_unavailable",
        "albedo-iroh is not installed on the daemon host, or could not check "
          <> checked
          <> ".",
      )
    IrohAddressesChanged ->
      sdk_http_api.Failure(
        412,
        "precondition_failed",
        "The pairing addresses changed since you loaded them. Reload them before applying your edits again.",
      )
    IrohInvitationForbidden ->
      sdk_http_api.Failure(
        403,
        "iroh_invitation_forbidden",
        "This invitation has expired, was already used, or was replaced.",
      )
    IrohInvitationUsed ->
      sdk_http_api.Failure(
        403,
        "iroh_invitation_used",
        "This invitation was already used to pair another app.",
      )
    IrohMoveRequired ->
      sdk_http_api.Failure(
        409,
        "iroh_move_required",
        "A paired app moves the relay with POST /server/iroh/moves, which keeps the old relay until this app connects through the new one.",
      )
    IrohMovePending ->
      sdk_http_api.Failure(
        409,
        "iroh_move_pending",
        "Another paired app is moving the relay. Try again when it finishes.",
      )
    IrohMoveNotFound ->
      sdk_http_api.Failure(
        404,
        "iroh_move_not_found",
        "No relay move is waiting for this confirmation. The relay did not change.",
      )
    IrohMoveUnproven ->
      sdk_http_api.Failure(
        409,
        "iroh_move_unproven",
        "Confirm the relay move through a connection on the new relay.",
      )
    IrohRelayUnreachable ->
      sdk_http_api.Failure(
        503,
        "iroh_relay_unreachable",
        "This computer could not reach the new relay. The relay did not change.",
      )
    DaemonUnavailable(detail) ->
      sdk_http_api.Failure(503, "daemon_unavailable", detail)
    AuthenticationRequired ->
      sdk_http_api.Failure(
        401,
        "authentication_required",
        "bearer authentication is required",
      )
    OriginForbidden ->
      sdk_http_api.Failure(403, "origin_forbidden", "origin is not allowed")
    RequestAuthorityInvalid ->
      sdk_http_api.Failure(
        403,
        "request_authority_invalid",
        "origin header must be unambiguous",
      )
    PreflightForbidden ->
      sdk_http_api.Failure(
        403,
        "preflight_forbidden",
        "preflight requests an unsupported method or header",
      )
    RouteNotFound(detail) -> sdk_http_api.Failure(404, "not_found", detail)
    ResourceNotFound ->
      sdk_http_api.Failure(404, "resource_not_found", "resource was not found")
    MethodNotAllowed ->
      sdk_http_api.Failure(
        405,
        "method_not_allowed",
        "method is not allowed for this resource",
      )
    RequestBodyTooLarge ->
      sdk_http_api.Failure(
        413,
        "request_body_too_large",
        "request body exceeds its limit",
      )
    UnsupportedEncoding ->
      sdk_http_api.Failure(
        415,
        "unsupported_encoding",
        "content encoding is unsupported",
      )
    UnsupportedTransferEncoding ->
      sdk_http_api.Failure(
        400,
        "unsupported_transfer_encoding",
        "transfer encoding is unsupported",
      )
    SettingsUnavailable(detail) ->
      sdk_http_api.Failure(503, "settings_unavailable", detail)
    InstanceChanged ->
      sdk_http_api.Failure(
        409,
        "instance_changed",
        "daemon instance or shutdown timeout is invalid",
      )
    ReloadUnavailable(detail) ->
      sdk_http_api.Failure(503, "reload_unavailable", detail)
    Unavailable(detail) ->
      sdk_http_api.Failure(
        503,
        "request_unavailable",
        scalars.take(detail, 4096),
      )
  }
}

fn move_transfer_status(code: String) -> Int {
  case code {
    "transfer_not_found" | "session_not_found" -> 404
    "transfer_conflict"
    | "move_in_progress"
    | "session_moved"
    | "transfer_state" -> 409
    "invalid_request" -> 400
    "profile_unavailable" -> 422
    _ -> 500
  }
}

fn transfer_status(code: String) -> Int {
  case code {
    "transfer_not_found" | "session_not_found" | "segment_not_found" -> 404
    "transfer_conflict"
    | "session_busy"
    | "session_exists"
    | "transfer_state"
    | "segment_incomplete"
    | "segment_conflict"
    | "segment_invalid"
    | "transfer_collision" -> 409
    "transfer_version"
    | "transfer_unsupported"
    | "transfer_extension_unavailable"
    | "transfer_protocol"
    | "profile_unavailable" -> 422
    "transfer_space" | "transfer_quota" -> 507
    "invalid_request" | "invalid_manifest" -> 400
    _ -> 500
  }
}

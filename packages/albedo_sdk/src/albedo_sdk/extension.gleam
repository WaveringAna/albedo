//// Extensions are ordered bundles of model context, tools, REPL modules, RPC routes, and request policies.

import albedo_clock
import albedo_http/route
import albedo_model as types
import albedo_model/size
import albedo_protect
import albedo_sdk/capabilities
import albedo_sdk/capability.{type Capability}
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/compaction
import albedo_sdk/context_limits
import albedo_sdk/editor_mcp
import albedo_sdk/extension/conflicts
import albedo_sdk/extension/grants
import albedo_sdk/follow
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/hook
import albedo_sdk/host
import albedo_sdk/hosts
import albedo_sdk/imagegen
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/local_agent
import albedo_sdk/location
import albedo_sdk/mail
import albedo_sdk/mcp_check
import albedo_sdk/migration
import albedo_sdk/modality_facts
import albedo_sdk/model_lists
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/oauth
import albedo_sdk/page
import albedo_sdk/peers
import albedo_sdk/platform.{type Platform}
import albedo_sdk/profiles
import albedo_sdk/reasoning_facts
import albedo_sdk/request_history
import albedo_sdk/retrieval
import albedo_sdk/selection
import albedo_sdk/session_control
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/settings/declared as declared_settings
import albedo_sdk/settings/view as settings_view
import albedo_sdk/startup
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sdk/usage_feed
import albedo_sdk/web_search
import albedo_sdk/worktree
import gleam/bool
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist
import sqlight

pub type Context {
  Context(
    session: String,
    kernel: kernel.Kernel,
    call_id: String,
    /// The turn that made the call. None when a restart recovers a call an
    /// earlier turn made.
    turn: Option(String),
    workspace: String,
    /// What the session's provider takes, so a tool never hands the model
    /// an image its next request would be refused for.
    images: types.ImageLimits,
    /// negative when the session's clips already exceed the request budget
    clip_room: Int,
    /// The store scoped to the extension whose tool runs. The composition
    /// sets it before the tool is invoked.
    storage: storage.Storage,
  )
}

/// A host route: calls whose method starts with `namespace.` reach its handler.
pub type Route =
  host.Route

pub type Tool {
  Tool(
    definition: types.Tool,
    invoke: fn(Context, String) -> Result(Output, Failure),
    recover: fn(Context) -> Option(Output),
  )
}

/// Why a tool call produced no result.
pub type Failure {
  /// The call did not work. The model is told why and the turn continues.
  Refused(String)
  /// The turn ends: the host could not record what the call did, and the
  /// model must not be invited to retry something that may already have run.
  Fatal(String)
}

/// A tool result: text, plus images the provider shows the model beside it.
pub type Output {
  Output(text: String, images: List(types.Image), failed: Bool)
}

/// Build a tool output containing only text, with no images.
pub fn text(value: String) -> Output {
  Output(value, [], False)
}

/// `tool` run on `arguments`, with a crash answered as a refusal: an
/// extension's bug costs the model one call rather than the turn.
pub fn invoke(
  tool: Tool,
  context: Context,
  arguments: String,
) -> Result(Output, Failure) {
  case albedo_protect.attempt(fn() { tool.invoke(context, arguments) }) {
    Ok(result) -> result
    Error(crash) ->
      Error(Refused(
        tool.definition.name
        <> " crashed: "
        <> crash
        <> ". Its effects are unknown; inspect them before any retry.",
      ))
  }
}

/// `tool`'s saved result for an interrupted call, or `None` if it saved
/// nothing or crashed looking.
pub fn recover(tool: Tool, context: Context) -> Option(Output) {
  case albedo_protect.attempt(fn() { tool.recover(context) }) {
    Ok(saved) -> saved
    Error(_) -> None
  }
}

/// A prepared contribution. Copies borrow its resources; the runtime adopts
/// and closes the accepted composition. Resource close callbacks must be idempotent.
pub type Managed {
  Managed(
    context: String,
    instructions: String,
    tools: List(Tool),
    python_modules: List(String),
    shared_python_modules: List(String),
    routes: List(Route),
    commands: List(command.Command(command.Invocation)),
    warnings: List(String),
    /// Hears the session's events; see `SessionEvent`.
    observe: fn(Session, SessionEvent) -> Nil,
    /// Asked as each turn goes, and may steer it; see `hook.Event`. Its
    /// `hook.Context` carries the session and this extension's handle bound
    /// to it.
    hook: Option(fn(hook.Context, hook.Event) -> hook.Verdict),
    /// Inner Python calls this hook observes, before or after execution.
    /// None receives every call, including calls added by future plugins.
    inner_hook_calls: Option(List(String)),
    close: fn() -> Nil,
    /// Hands the contribution's resources from its preparation to the
    /// runtime; called only by the runtime, before the composition is
    /// published. Refusal closes the entire candidate, including contributions
    /// already adopted. A contribution without resources answers `Ok(Nil)`.
    adopt: fn() -> Result(Nil, String),
    /// Called once when an accepted composition becomes available, before
    /// session work can use it. Persist small local state only. The handle
    /// is built for this session and extension at publication.
    published: Option(fn(storage.Storage) -> Result(Nil, String)),
  )
}

/// A contribution with explicitly attached lifecycle callbacks. Copies borrow
/// its resources; only the runtime adopts or closes the accepted composition.
pub opaque type Owned {
  Owned(value: Managed)
}

/// Attach adoption and close callbacks to a prepared contribution.
/// Construction invokes neither callback. The runtime adopts the winner and
/// closes rejected or replaced resources. `close` must be idempotent.
pub fn owned(
  contribution: Managed,
  adopt: fn() -> Result(Nil, String),
  close: fn() -> Nil,
) -> Owned {
  Owned(Managed(..contribution, adopt:, close:))
}

/// Host projection for composition and lifecycle integration; does not transfer
/// ownership or change the resource's lifetime.
pub fn owned_value(owned: Owned) -> Managed {
  owned.value
}

/// Whom a resource allocated during session preparation belongs to: the
/// preparation process until the runtime adopts the composition, then the
/// runtime alone. A resource watches both from the moment it exists, so it
/// ends with whichever goes first, and never depends on its handle reaching
/// the runtime.
pub opaque type PreparationOwner {
  PreparationOwner(preparer: process.Pid, runtime: process.Pid)
}

/// The calling process preparing a composition for `runtime`.
pub fn preparation_owner(runtime: process.Pid) -> PreparationOwner {
  PreparationOwner(preparer: process.self(), runtime:)
}

/// The process that created this preparation owner. Resources monitor it
/// until adoption transfers their lifetime to the runtime.
pub fn preparer(owner: PreparationOwner) -> process.Pid {
  owner.preparer
}

/// The runtime process that may adopt resources allocated during preparation.
/// Resources monitor it from startup and retain that monitor after adoption.
pub fn runtime_owner(owner: PreparationOwner) -> process.Pid {
  owner.runtime
}

/// What a `ManagedPlugin` or an `OwnedManagedPlugin` prepares for: one
/// session snapshot in its workspace, with the owner an owned contribution's
/// resources belong to.
pub type Preparation {
  Preparation(
    owner: PreparationOwner,
    /// Extension names and plugin kinds selected for skill eligibility.
    skill_capabilities: List(String),
    /// The daemon's reads over agents' letters (`sdk/mail`).
    letters: mail.Letters,
    session: String,
    workspace: String,
    /// Resolve this session's authorized editor MCP overlay, or `None` when
    /// it has none. Catalogue lookup and save callbacks retain the captured
    /// revision, so an old preparation cannot publish into a newer catalogue.
    /// Resolution allocates no MCP client. Marker and authorization failures
    /// return errors. The daemon owns the overlay state.
    editor_overlay: fn() -> Result(Option(editor_mcp.Overlay), String),
    /// Read the webhook intake listener's port now, or `Error(Nil)` while it
    /// has none. The port can disappear while the daemon runs, so read it
    /// each time an address is shown (`sdk/webhook_address`).
    intake_port: fn() -> Result(Int, Nil),
    /// This session's capability preferences, read when called: the global
    /// choices in `capabilities.json` with the session's own over them
    /// (`sdk/capabilities`). Call it only when there is something to choose
    /// among, so an empty selection reads and validates nothing.
    preferences: fn() -> Result(capabilities.Preferences, String),
    /// The directory to read this session's project files from, or why
    /// there is none right now, such as a host out of reach. A local
    /// workspace is read in place. A remote one is read from the daemon's
    /// mirror of it, which the host refreshes from the workspace's host when
    /// it is a few seconds old.
    project_files: fn() -> Result(String, String),
    /// The instruction files this session loads, rendered as model context,
    /// and warnings about files it skipped. The argument is the user's home,
    /// whose `.agents` and `.albedo` hold the global files. The host finds
    /// the files in the workspace's project files, that home, and albedo's
    /// built-in ones, and keeps those the session's preferences select.
    instructions: fn(String) -> Result(#(String, List(String)), String),
    /// The hosts workspaces live on, reached over ssh (`sdk/hosts`). A
    /// session opening must not wait on a host, so ask `exists` with a wait
    /// of 0 here.
    hosts: hosts.Hosts,
    /// The host's worktree service over this session's enabled providers
    /// (`sdk/worktree.Worktrees`).
    worktrees: worktree.Worktrees,
    /// The worktree origins linked workspace groups read (`sdk/links`).
    origins: worktree.Origins,
    /// The store scoped to the extension that prepares.
    storage: storage.Storage,
  )
}

/// What a `GlancePlugin`'s `read` receives: the session whose sidebar it
/// reads, its workspace, and this extension's storage handle bound to it.
pub type Sidebar {
  Sidebar(
    session: String,
    workspace: String,
    /// The worktree origins linked workspace groups read (`sdk/links`).
    origins: worktree.Origins,
    storage: storage.Storage,
  )
}

/// What a `StartupPlugin` receives once per install.
pub type Startup {
  Startup(
    /// The daemon's inbox, for posting to sessions (`sdk/input`).
    inbox: input.Inbox,
    /// Announce committed changes to clients, as `Daemon.invalidate` does.
    /// Call it after the state change commits, never from a storage
    /// transaction. It does not write feature state.
    invalidate: fn(List(String), List(String), Bool) -> Nil,
    /// The daemon's saved extension selection (`sdk/selection`).
    selection: selection.Selection,
    /// Typed peer service registry for extensions declaring `Providers`.
    peers: peers.Peers,
    /// The store scoped to the extension whose startup runs. `install` sets
    /// it for each extension.
    storage: storage.Storage,
    /// Post an unsolicited event frame to a session's attached kernel
    /// (`sdk/kernel.Events`). Its `post` names any session, so the capability
    /// needs `Sessions` beside `KernelEvents`.
    kernel_events: kernel.Events,
    /// The MCP servers a session's ACP editor supplies now
    /// (`sdk/editor_mcp.Servers`). It names any session, so the capability
    /// needs `Sessions` beside `EditorOverlay`.
    editor_servers: editor_mcp.Servers,
  )
}

/// Instructions, tools, Python modules, and host routes contributed together.
pub type ToolContribution {
  ToolContribution(
    instructions: String,
    tools: List(Tool),
    python_modules: List(String),
    shared_python_modules: List(String),
    routes: List(Route),
  )
}

pub const empty_tool_contribution =
  ToolContribution(
    instructions: "",
    tools: [],
    python_modules: [],
    shared_python_modules: [],
    routes: [],
  )

/// A plugin a `StartupPlugin` returns, built after startup so its closures
/// capture what startup created. Each variant becomes the `Plugin` of the
/// same name and payload. Only these kinds are read after startup runs. The
/// host reads every other kind before startup or from the declarations, so
/// declare those statically.
pub type Started {
  StartedTool(contribution: ToolContribution)
  StartedCommand(commands: List(command.Command(command.Invocation)))
  StartedOwnedManaged(prepare: fn(Preparation) -> Result(Option(Owned), String))
  StartedManaged(prepare: fn(Preparation) -> Result(Managed, String))
  StartedService(service: Service)
  StartedTransfer(adapter: transfer.Adapter)
  StartedHook(
    hook: fn(hook.Context, hook.Event) -> hook.Verdict,
    inner_hook_calls: fn() -> Option(List(String)),
  )
}

pub type ExternalAnswer {
  ExternalAnswer(session: String, letter_id: String, text: String)
}

/// What a session reports to its managed extensions as it works, in order.
/// `observe` runs inside the session actor, so it must only send and return.
pub type SessionEvent {
  /// A provider call of a turn succeeded.
  CallSent(call: SentCall)
  /// A turn's inputs are committed and its work begins. `isolated` is the
  /// inbox letter the turn answers when it reads one outside event alone,
  /// the letter `ExternalAnswer.letter_id` names when it completes.
  TurnStarted(isolated: Option(String))
  /// A turn's model began to answer: a request of the turn streamed its first
  /// thinking, text, or tool call arguments, or returned them whole. Heard
  /// once for each request that answers, never for one restarted or failed
  /// before it did.
  Responding
  /// A turn's model is writing a tool call: `name` is the tool and `code` is
  /// the last 512 scalars of a Python call's code so far, empty when there
  /// is none. Heard whenever the session shows a generating progress
  /// snapshot, at most about ten times a second.
  CallWriting(name: String, code: String)
  /// A turn failed before it finished; heard just before `TurnEnded`, only
  /// when the run failed and was not cancelled.
  TurnFailed(reason: String)
  /// A turn ended; a cancelled one was stopped before it finished.
  TurnEnded(cancelled: Bool)
  /// A forced compaction rewrote the history the next turn sends.
  Compacted
  /// Something new reached the session: a submit, a note, a wake, or a
  /// change of model, effort, workspace, or extensions.
  Stirred
  /// An idle session came back after a daemon restart, still waiting on
  /// work that will wake it, and rebuilt its last turn call: the request it
  /// sent, checked against that call's prefix identity, with the call's
  /// usage. Its timing is the latest send of that prefix, the turn call or
  /// one of the `pings` background calls that repeated it since.
  Restored(call: SentCall, pings: Int)
}

/// One successful provider call, as it went out.
pub type SentCall {
  SentCall(
    request: types.Request,
    /// The prefix identity its request row carries.
    prefix: request_history.Prefix,
    usage: Option(types.Usage),
    /// Where the request asked the provider to cache.
    marks: List(types.CacheMark),
    /// The saved profile, endpoint, and protocol it was sent through.
    profile: String,
    endpoint: String,
    protocol: types.Protocol,
    started_ms: Int,
    finished_ms: Int,
  )
}

/// What a managed extension can ask of the session reporting to it.
pub type Session {
  Session(
    id: String,
    /// Sends `request` on the session's upstream as exclusive work that
    /// never reaches the transcript or the stream; its provider request row
    /// carries `prefix` and the kind `background`. Blocks until the call
    /// ends and answers its usage and reply text; fails at once while
    /// another run holds the session or its kernel is released.
    call: fn(types.Request, request_history.Prefix) ->
      Result(compaction.Answer, String),
    /// Asks the session to prepare its extensions again, noting `reason` in
    /// the transcript. Answers at once; the session declines while a turn is
    /// running, so call it again when the next one ends.
    refresh: fn(String) -> Nil,
    /// Whether work that will wake the session is under way: a background
    /// job not started as a service, local or on a remote host, or an open
    /// child (or one beneath it) in a turn or itself waiting on such a job.
    awaited: fn() -> Bool,
  )
}

pub type Prepared {
  Prepared(extension: String, value: Managed)
}

/// Locally known facts about one model, read from a catalog rather than guessed.
pub type ModelInfo {
  ModelInfo(
    model: String,
    provider: String,
    /// The window a session gets unless its cap is raised.
    context_tokens: Option(Int),
    /// The largest window the provider allows once the user raises the cap;
    /// `None` when it offers nothing past `context_tokens`.
    max_context_tokens: Option(Int),
    max_output_tokens: Option(Int),
    input_modalities: List(String),
    endpoint: Option(String),
    environment: List(String),
    source: String,
    /// The reasoning efforts the model takes, lowest first, as its catalog
    /// reads them from the provider's own names.
    efforts: List(types.Effort),
    /// Known default or adapter fallback, identified by default_effort_source.
    default_effort: Option(types.Effort),
    /// Whether the default is advertised or an adapter fallback.
    default_effort_source: String,
    /// Human-facing catalog name; model remains the request identity.
    display_name: Option(String),
  )
}

/// A ModelInfo with only identity filled in: the base a catalog constructor
/// record-updates per model rather than passing dummy values for every field.
pub fn blank_model(model: String, provider: String) -> ModelInfo {
  ModelInfo(
    model,
    provider,
    None,
    None,
    None,
    [],
    None,
    [],
    "",
    [],
    None,
    "provider",
    None,
  )
}

/// Serve a catalog entry through a provider's endpoint. The request id and
/// credential names belong to that provider, not necessarily the catalog.
pub fn served_model(
  info: ModelInfo,
  model id: String,
  provider provider: String,
  endpoint url: String,
  environment keys: List(String),
) -> ModelInfo {
  ModelInfo(
    ..info,
    model: id,
    provider:,
    endpoint: Some(url),
    environment: keys,
  )
}

/// `request` at the effort `info` lists nearest the one it asks for, by
/// `types.within_efforts`, and at none for a model it lists none for or one
/// the catalog does not know: the rule of a provider whose catalog lists each
/// model's efforts.
pub fn within_listed_efforts(
  request: types.Request,
  info: Option(ModelInfo),
) -> types.Request {
  option.map(info, fn(info) { info.efforts })
  |> option.unwrap([])
  |> types.within_efforts(request, _)
}

/// The reasoning effort Albedo asks for in place of the provider's own
/// default: high, or the level the model takes nearest it by
/// `types.nearest_effort`. Models without reasoning levels return `None`.
fn albedo_default_effort(efforts: List(types.Effort)) -> Option(types.Effort) {
  types.nearest_effort(types.High, efforts)
}

/// `info` with `albedo_default_effort` of its efforts as its default, reported
/// with `default_effort_source` `albedo`. A model without reasoning levels
/// keeps its default unknown.
pub fn with_albedo_default(info: ModelInfo) -> ModelInfo {
  case albedo_default_effort(info.efforts) {
    Some(level) ->
      ModelInfo(
        ..info,
        default_effort: Some(level),
        default_effort_source: "albedo",
      )
    None -> ModelInfo(..info, default_effort: None)
  }
}

/// `info` with `tokens` as its default window, as the model fact `fact` says.
/// A larger window the catalog knows stays available once the user raises the
/// cap, and `source` names the fact after the catalog.
pub fn with_context_limit(
  info: ModelInfo,
  tokens: Int,
  fact: String,
) -> ModelInfo {
  let ceiling = case info.max_context_tokens, info.context_tokens {
    Some(max), Some(ctx) -> Some(int.max(max, ctx))
    Some(max), None -> Some(max)
    None, Some(ctx) -> Some(ctx)
    None, None -> None
  }
  let max_context_tokens = case ceiling {
    Some(max) if max > tokens -> Some(max)
    _ -> None
  }
  ModelInfo(
    ..info,
    context_tokens: Some(tokens),
    max_context_tokens:,
    source: append_source(info.source, fact),
  )
}

/// `info` with the reasoning efforts (and optional provider default) from a
/// model fact. When the fact omits a default, an Albedo fallback default
/// follows the new list and a provider default is kept only if the new list
/// still offers it.
pub fn with_reasoning(
  info: ModelInfo,
  efforts: List(types.Effort),
  default_effort: Option(types.Effort),
  fact: String,
) -> ModelInfo {
  let #(default_effort, default_effort_source) =
    reasoning_facts.resolve_default(
      efforts,
      default_effort,
      info.default_effort,
      info.default_effort_source,
      albedo_default_effort,
    )
  ModelInfo(
    ..info,
    efforts:,
    default_effort:,
    default_effort_source:,
    source: append_source(info.source, fact),
  )
}

/// `info` with the input modalities stated by a model fact.
fn with_input_modalities(
  info: ModelInfo,
  input_modalities: List(String),
  fact: String,
) -> ModelInfo {
  ModelInfo(..info, input_modalities:, source: append_source(info.source, fact))
}

fn append_source(current: String, addition: String) -> String {
  case current {
    "" -> addition
    source -> source <> "; " <> addition
  }
}

pub type ModelCatalog {
  ModelCatalog(
    lookup: fn(String, Option(String)) -> Option(ModelInfo),
    /// The ids listed for a provider and endpoint. A remote listing that
    /// discovers an environment key account reads it with the runtime's key
    /// environment lookups, the third argument.
    list: fn(String, Option(String), KeyEnvironment) -> Listing,
    /// Refetches a file this catalog keeps besides its model list (the
    /// models.dev download), whatever its age, and reports a failed fetch.
    reload: Option(fn() -> Result(Nil, String)),
  )
}

/// What a catalog lists for one provider or endpoint.
pub type Listing {
  /// Not this catalog's provider or endpoint.
  Unlisted
  /// Ids the catalog already holds.
  Local(ids: List(String))
  /// Ids a provider must be asked for. The host caches them under `key`,
  /// which names everything the list depends on (endpoint, account); a
  /// failed `fetch` returns an error, never a fallback. `fallback` shows
  /// until the first fetch lands.
  Remote(
    key: String,
    fetch: fn() -> Result(List(String), String),
    fallback: List(String),
  )
  /// the picker can hide ids that routing and explicit switches still accept
  Shown(
    listing: Listing,
    choices: fn(List(String), List(String)) -> List(String),
  )
}

pub type ModelContext {
  ModelContext(
    /// do not write request state during resolve
    home: String,
    session: String,
    profile: String,
    provider: String,
    model: String,
    protocol: types.Protocol,
    effort: Option(types.Effort),
    tier: Option(String),
    /// Whether this session explicitly requested provider fast mode.
    fast: Bool,
    cyber_access: Option(String),
    /// The runtime's key environment lookups, for key account readers.
    keys: KeyEnvironment,
    /// The store scoped to the provider extension asked. The dispatchers in
    /// this module set it before calling a provider's callback.
    storage: storage.Storage,
  )
}

/// Where a session's requests go. A provider streams albedo's request types
/// over whatever wire it speaks and explains failures the user can act on.
pub type Upstream {
  Upstream(
    /// The provider base url; catalogs use it to tell shared model ids apart.
    endpoint: String,
    /// The shape of the replay items this upstream produces and accepts.
    protocol: types.Protocol,
    stream: fn(types.Request, fn(types.Event) -> types.Control) ->
      Result(types.Turn, types.Error),
    explain: fn(types.Error) -> Option(String),
    /// The non-secret label of the account that served the most recent
    /// request, when the provider has an account pool to name one from.
    account: fn() -> Option(String),
    /// Where this upstream marks a request's cached prefixes; empty when the
    /// provider decides what to cache on its own.
    cache_marks: fn(types.Request) -> List(types.CacheMark),
    images: types.ImageLimits,
    /// The output limit a request that names none is sent with. A provider
    /// declares `NoCeiling`, or `ProviderCeiling` when its wire takes none;
    /// `runtime.upstream` replaces `NoCeiling` with the model's catalogued
    /// ceiling, or `FallbackCeiling` without one, and fills it into every
    /// request.
    output: OutputCeiling,
    /// Actual session effort, filled by runtime binding after resolving intent.
    resolved_effort: Option(types.Effort),
    /// The catalog answer `runtime.upstream` bound this route's limits to, so
    /// compaction weighs the model the request is sent to. Providers leave it
    /// None.
    model_info: Option(ModelInfo),
    /// The provider's own count of the input tokens a request would take,
    /// asked of its count endpoint. None when the route has none; nothing
    /// estimates one in its place.
    count: Option(fn(types.Request) -> Result(Int, types.Error)),
    /// The provider's file store, when its wire can name an uploaded file in
    /// a request (`types.HeldData`). None for every other route.
    files: Option(Files),
    /// Whether the model loop asks this route to keep a turn's conversation
    /// (`types.Thread`), so the next turn sends only what is new. True only
    /// where the person who set the route up also runs what keeps it.
    keeps_threads: Bool,
  )
}

/// A provider's file store: a client uploads a file once, and later requests
/// name it instead of carrying its bytes.
pub type Files {
  Files(
    /// Stores `bytes` as a file with the given name and MIME type, answering
    /// the provider's id for it.
    upload: fn(String, String, BitArray) -> Result(String, FileFailure),
    /// Deletes the file with this id. One the provider no longer has counts
    /// as deleted.
    delete: fn(String) -> Result(Nil, FileFailure),
  )
}

/// A file call the provider refused, with its status, or could not be made.
pub type FileFailure {
  FileFailure(status: Option(Int), detail: String)
}

pub type OutputCeiling {
  /// The model's own output ceiling, the window it shares with the prompt
  /// when the catalogue knows one, and the catalogue that gave them.
  ModelCeiling(tokens: Int, window: Option(Int), source: String)
  /// No catalogue gives the model a ceiling, so requests get `output_fallback`,
  /// clamped to the window when the catalogue knows one.
  FallbackCeiling(window: Option(Int))
  /// What a provider declares; a request without a limit goes without one.
  NoCeiling
  /// The provider applies its own output limit, so albedo fills none: it
  /// refuses the field (the ChatGPT backend), or routes by it (OpenRouter).
  ProviderCeiling
}

/// `request` as `upstream` sends it. Under a model or fallback ceiling, a
/// request that names no output limit gets the ceiling clamped to the room
/// the window leaves, and every request carries that room in its options.
/// `NoCeiling` and `ProviderCeiling` send the request unchanged.
///
/// The room depends on the route's calibration, which any call can move, so
/// a request is resolved once: one that already carries its room is returned
/// as it is. The model loop resolves each attempt before it streams, and
/// streams, reports, and records that one request; a restored call reads both
/// values from its row. A call that derives from a sent one with another
/// prompt, such as an in-band memory, clears `output_room` to be resolved for
/// its own prompt.
pub fn as_sent(upstream: Upstream, request: types.Request) -> types.Request {
  resolve_output(upstream, request, fn(window) {
    output_room(window, request, upstream.endpoint)
  })
}

/// Like `as_sent`, sizing the prompt from `prompt` (a provider count or
/// reported usage plus estimated delta) instead of re-estimating the whole
/// request from bytes.
pub fn as_sent_sized(
  upstream: Upstream,
  request: types.Request,
  prompt: size.Total,
) -> types.Request {
  resolve_output(upstream, request, fn(window) {
    output_room_for(window, prompt)
  })
}

fn resolve_output(
  upstream: Upstream,
  request: types.Request,
  room_for: fn(Option(Int)) -> Option(Int),
) -> types.Request {
  use <- bool.guard(option.is_some(request.options.output_room), request)
  let fill = fn(tokens, window) {
    let room = room_for(window)
    let options = types.Options(..request.options, output_room: room)
    let limit = case request.max_output_tokens {
      None -> Some(clamp_output(tokens, room).tokens)
      limit -> limit
    }
    types.Request(..request, max_output_tokens: limit, options:)
  }
  case upstream.output {
    ModelCeiling(tokens, window, _) -> fill(tokens, window)
    FallbackCeiling(window) -> fill(output_fallback, window)
    NoCeiling | ProviderCeiling -> request
  }
}

/// The output limit a request is sent with, and whether the window clamped it.
pub type OutputLimit {
  OutputLimit(tokens: Int, clamped: Bool)
}

/// The model's ceiling, or less when the window leaves less room after the
/// prompt: providers refuse a prompt plus limit over the window. Uses the
/// request's recorded `output_room` when already resolved, else estimates from
/// `request` on `endpoint`. Never below `output_floor`.
pub fn output_limit(
  tokens: Int,
  window: Option(Int),
  request: types.Request,
  endpoint: String,
) -> OutputLimit {
  let room =
    option.lazy_or(request.options.output_room, fn() {
      output_room(window, request, endpoint)
    })
  clamp_output(tokens, room)
}

fn clamp_output(tokens: Int, room: Option(Int)) -> OutputLimit {
  case room {
    Some(room) if room < tokens -> OutputLimit(room, True)
    _ -> OutputLimit(tokens, False)
  }
}

/// The output `window` leaves after `prompt`, never below `output_floor`.
/// Reserves `request_reserve` plus 5% of `prompt.estimated` so small
/// byte-estimate drift does not push the request past the window.
pub fn output_room_for(window: Option(Int), prompt: size.Total) -> Option(Int) {
  use window <- option.map(window)
  let tokens = prompt.measured + prompt.estimated
  let reserve = request_reserve + prompt.estimated / estimated_margin_divisor
  int.max(window - tokens - reserve, output_floor)
}

/// The output `window` leaves after `request`'s estimated prompt, never below
/// `output_floor`.
pub fn output_room(
  window: Option(Int),
  request: types.Request,
  endpoint: String,
) -> Option(Int) {
  let prompt =
    size.estimate_request(
      size.Route(endpoint, request.model, size.by_bytes),
      option.unwrap(request.instructions, ""),
      request.tools,
      request.input,
    )
  output_room_for(window, size.total([prompt]))
}

/// What a provider adds around a request: framing and its own system text.
const request_reserve = 1024

/// Extra safety margin (1/20 = 5%) applied only to unmeasured estimated tokens.
const estimated_margin_divisor = 20

const output_floor = 32_768

/// The output limit for a model no catalogue gives one: the median of
/// models.dev's output limits (2,119 models, November 2026).
pub const output_fallback = 65_536

pub type FastMode {
  FastAvailable(mode: String, source: String)
  FastUnavailable(reason: String)
  FastUnknown(reason: String)
}

/// sessions store `id`, not the label shown in the picker
pub type Tier {
  Tier(id: String, label: String, detail: Option(String))
}

/// `default` is None when the provider's default is not among the choices
pub type Tiers {
  Tiers(list: List(Tier), default: Option(String), source: String)
  TiersUnavailable(reason: String)
  TiersUnknown(reason: String)
}

/// What an extension does with a saved profile that names it. Each field but
/// the first is None when it cannot; one that chats starts from
/// `chat_provider`.
pub type ModelProvider {
  ModelProvider(
    catalog_provider: String,
    /// None when its profiles cannot chat, which keeps them out of every model
    /// picker and from being the default (`chats`).
    resolve: Option(fn(ModelContext) -> Option(Result(Upstream, String))),
    /// None when this adapter does not implement fast mode.
    fast_mode: Option(fn(ModelContext) -> FastMode),
    tiers: Option(fn(ModelContext) -> Tiers),
    /// Embeds texts with the context's model.
    embed: Option(
      fn(ModelContext, retrieval.Texts) ->
        Result(List(retrieval.Vector), String),
    ),
    /// Scores lines with the context's model.
    attend: Option(
      fn(ModelContext, retrieval.Question) -> Result(retrieval.Scores, String),
    ),
  )
}

/// A provider whose profiles chat and do nothing else.
pub fn chat_provider(
  catalog_provider: String,
  resolve: fn(ModelContext) -> Option(Result(Upstream, String)),
) -> ModelProvider {
  ModelProvider(catalog_provider, Some(resolve), None, None, None, None)
}

/// How to start the external agent a saved profile names, as the profile's
/// extension read it.
pub type AgentLaunch {
  AgentLaunch(
    /// The path of the agent's program.
    executable: String,
    arguments: List(String),
    /// Variables added to the agent's environment.
    environment: List(#(String, String)),
    /// The value of the agent's `mode` option. None keeps the agent's own.
    mode: Option(String),
    flavor: profiles.AgentFlavor,
  )
}

/// never save this with the session. it holds the proxy key
pub type AgentProxy {
  AgentProxy(
    /// A kernel helper script that speaks the agent's protocol on stdio. One
    /// that cannot go on writes `{"relay_error": "<reason>"}` as a line and
    /// exits.
    helper: String,
    /// The daemon adds `profile`, `flavor` and `instructions` before sending this on stdin.
    settings: Dict(String, Json),
    /// The remote profile's name, which usage rows name as the provider.
    profile: String,
  )
}

/// listing models must not rotate the session's account
pub type ProxiedAgent {
  ProxiedAgent(
    profile: String,
    model: String,
    flavor: profiles.AgentFlavor,
    connect: fn(String, String, String, KeyEnvironment) ->
      Result(AgentProxy, String),
  )
}

/// What an extension deletes when a session is deleted: its rows for the
/// session, inside the delete's transaction.
pub type Cleaner =
  fn(sqlight.Connection, String) -> Result(Nil, String)

pub type Plugin {
  ContextPlugin(load: fn(String) -> Result(String, String))
  /// A static session contribution: instructions, tools, Python modules, and
  /// routes. `tools` may be empty, as in a module-only binding. Static
  /// declarations must not do I/O or allocate resources. Functions stored in
  /// them run later at their host boundary.
  ToolPlugin(contribution: ToolContribution)
  /// Allocates resources that watch both preparer and runtime before any
  /// observable work. Either owner dying ends the resource before adoption.
  /// Only the runtime may adopt it, through a bounded control call that drops
  /// the preparer monitor and keeps the runtime monitor. Business work waits
  /// for adoption; repeated adoption by that runtime succeeds. Some attaches
  /// the lifecycle explicitly; None retains no resource or contribution.
  OwnedManagedPlugin(prepare: fn(Preparation) -> Result(Option(Owned), String))
  /// Prepares a session snapshot from the same `Preparation` an
  /// `OwnedManagedPlugin` receives: the session, its workspace, this
  /// extension's storage handle bound to the session, and the host's
  /// services, gated by the extension's `uses`. Its `owner` adopts nothing
  /// here. Legacy resource allocators have only returned-value cleanup: the
  /// host closes returned values, and a failing callback releases its
  /// allocations. Use `OwnedManagedPlugin` for resources that must survive
  /// preparation handoff safely. `empty()` supplies no-op lifecycle
  /// callbacks.
  ManagedPlugin(prepare: fn(Preparation) -> Result(Managed, String))
  /// Session commands shared by the CLI menu and the kernel's `commands` object.
  CommandPlugin(commands: List(command.Command(command.Invocation)))
  /// A static hook, asked as each turn goes; see `hook.Event`. The host
  /// asks it with a `hook.Context` that carries the session, its workspace,
  /// and this extension's handle bound to the session, exactly as it asks a
  /// managed contribution's hook. Use a managed contribution only when the
  /// hook needs something prepared, such as `Preparation.letters`.
  /// The host resolves `inner_hook_calls` whenever it reads the static declaration.
  /// `None` reports every inner call. `Some(names)` reports the named calls.
  /// `Some([])` skips inner calls. Lifecycle events still reach the hook.
  /// Use hook_plugin for unrestricted reporting.
  HookPlugin(
    hook: fn(hook.Context, hook.Event) -> hook.Verdict,
    inner_hook_calls: fn() -> Option(List(String)),
  )
  /// Import these modules into the spare. Session preparation decides whether
  /// the kernel should set up their bindings after adopting the spare.
  PythonPreloadPlugin(modules: List(String))
  /// Records a final answer to an isolated external input. The callback runs
  /// inside the turn completion transaction and may only write its own tables.
  ExternalAnswerPlugin(
    record: fn(sqlight.Connection, ExternalAnswer) -> Result(Nil, String),
  )
  CompactionPlugin(strategy: compaction.Strategy)
  /// A layer over whichever compaction strategy is active.
  NotesPlugin(notes: compaction.Notes)
  /// Stored folds any compaction strategy can read through its context. The
  /// folds' `apply` receives this extension's storage handle.
  FoldPlugin(folds: compaction.ScopedFolds)
  /// This extension calls the shared library that declares `owner`. The
  /// host grants this extension's handle that owner, so the library's
  /// functions run their SQL under the owner's handle (`storage.as_owner`).
  FeaturePlugin(owner: storage.Owner)
  /// Read a retained ACP plan with this extension's session-bound storage.
  AcpPlanPlugin(
    read: fn(storage.Storage, String) -> Result(List(json.Json), String),
  )
  /// A catalog answers only for models and providers it actually lists.
  ModelsPlugin(catalog: ModelCatalog)
  /// A provider turns one tagged saved profile into its upstream.
  ModelProviderPlugin(provider: ModelProvider)
  /// Authenticated capability for the exact selected account; unavailable is False,
  /// a failed verification is Error. Only Codex contributes Blue.
  CyberAccessPlugin(check: fn(ModelContext) -> Result(Bool, String))
  /// One authenticated account snapshot for all models in a picker page.
  /// None is unverified metadata; never infer unsupported from a missing field.
  CyberCatalogPlugin(
    check: fn(ModelContext) -> Result(List(#(String, Option(Bool))), String),
  )
  /// A browser sign-in the daemon runs on behalf of clients.
  LoginPlugin(login: oauth.Login)
  /// Sign-ins named at request time, such as one per configured MCP server.
  /// `resolve(home, provider)` is None for a provider it does not serve, and
  /// may reach the network to describe one it does, with the provider its
  /// record shows. `keep(creds, provider,
  /// credential)` returns creds.json with a completed sign-in's credential
  /// in place, instead of storing it as a provider account. It runs under
  /// the settings lock, so it must be pure.
  LoginResolverPlugin(
    resolve: fn(String, String) -> Option(Result(oauth.Resolved, String)),
    keep: fn(Dynamic, String, Dynamic) -> Result(Dynamic, String),
  )
  /// HTTP routes the daemon serves under `/extensions/<extension>/` while the extension
  /// is enabled globally.
  ServicePlugin(service: Service)
  /// Runs once per install after the schema transaction commits, in registry
  /// and plugin order, before later core data migrations in `server.start`.
  /// An extension ties its long-lived resources to the store lifetime itself,
  /// for example with `store.stop_before_close`. The host does not roll back an
  /// earlier successful startup if a later startup or dependency check fails.
  ///
  /// `start` returns the plugins that need what it started, such as routes,
  /// a service, or commands that capture a process handle. They join the
  /// extension right after this plugin, so its other contributions reach
  /// the started resource through the closures they carry, without a
  /// process-wide lookup. `Started` lists the kinds it may return. The
  /// default selection is checked again with the returned plugins in place.
  StartupPlugin(start: fn(Startup) -> Result(List(Started), String))
  /// A bounded read-only sidebar, independent of command invocation. `read`
  /// receives the session it reads for and this extension's storage handle,
  /// bound to that session (`Sidebar`).
  GlancePlugin(
    read: fn(Sidebar) -> Result(page.Glance, String),
    resource_url: fn(String, String) -> String,
  )
  /// Human client bindings for this extension's actual command catalog.
  ClientPlugin(commands: List(client_api.Command))
  /// SQLite upgrades owned by this extension, applied by the host at startup.
  MigrationPlugin(migration: Migration)
  /// Rows this extension keeps for a session, deleted with it. Every
  /// installed extension's runs, enabled or not: its rows still belong to the
  /// session.
  CleanPlugin(clean: Cleaner)
  /// Versioned durable-state declarations, including disabled extensions.
  TransferPlugin(adapter: transfer.Adapter)
  /// A web search this extension answers with its own sign-in.
  SearchPlugin(provider: web_search.Provider)
  WorktreePlugin(provider: worktree.Provider)
  /// An image-generation driver using this extension's own credentials.
  ImagegenPlugin(provider: imagegen.Provider)
  /// The settings this extension reads from its own section of
  /// extensions.json, which the daemon lists and saves for it.
  SettingsPlugin(declaration: settings.Declaration)
  /// Accounts the daemon's quota poller reads usage for. Every installed
  /// extension's source is polled, enabled or not.
  QuotaPlugin(source: usage_feed.Source)
  /// Model rules for saved profiles that name this extension. Core asks the
  /// installed extension the profile names, enabled or not.
  ProfileModelPlugin(rules: ProfileModel)
  /// Saved profiles that name this extension run their turns through an
  /// external agent instead of an upstream. `launch` returns how to start a
  /// profile's agent, or an error naming what the profile lacks.
  AgentPlugin(launch: fn(profiles.Provider) -> Result(AgentLaunch, String))
  AgentProxyPlugin(agent: fn(String) -> Option(Result(ProxiedAgent, String)))
  /// The environment variables that may hold an API key for an endpoint,
  /// given the home and the endpoint. The runtime composes every declared
  /// lookup into one `KeyEnvironment` and passes it to key account readers,
  /// which read the named variables as environment accounts.
  KeyEnvironmentPlugin(names: fn(String, String) -> List(String))
  /// Keeps this extension's rows in step with core history forks and
  /// truncations and with worktree removal, inside the transaction that makes
  /// the change. Every declared extension's runs, enabled or not and
  /// quarantined or not.
  FollowPlugin(follow: follow.Follower)
  /// Scheduled prompts this extension keeps. The registry's dispatcher asks
  /// every declared extension's `due`, quarantined ones included, on each
  /// tick and delivers what it returns. The extension owns its rows, timing, and repetition.
  /// `due` receives this extension's storage handle.
  SchedulePlugin(due: fn(storage.Storage, Int) -> Result(List(Due), String))
  /// Counts this extension reports for a window of time, for `GET /stats`
  /// and the yearly wrapped. `facts` receives this extension's storage
  /// handle and reads only its own tables. Every installed extension's runs,
  /// enabled or not, since its rows still describe what was done.
  StatsPlugin(
    facts: fn(storage.Storage, StatsWindow) -> Result(List(StatsFact), String),
  )
  /// The names people call this extension's tools by, for `GET /stats`:
  /// given tool names transcripts recorded, `names` answers pairs of a
  /// recorded name and the name to report instead, such as
  /// `web-extract/web_search` for an MCP tool. Names it does not know are
  /// left out. Every installed extension's runs, enabled or not.
  ToolNamesPlugin(
    names: fn(storage.Storage, List(String)) ->
      Result(List(#(String, String)), String),
  )
  /// Checks for the daemon's `mcp` settings group, which saves configured
  /// MCP servers across extensions.json and creds.json.
  McpServersPlugin(servers: McpServers)
  /// Starts an ACP editor's candidate MCP servers once, given the session
  /// workspace, and returns their catalogues without publishing them.
  /// `sign_ins` are the sign-ins of its HTTP servers the editor gave no
  /// `Authorization` header.
  EditorMcpPlugin(
    probe: fn(List(editor_mcp.McpServer), String) ->
      Result(editor_mcp.Catalogues, String),
    sign_ins: EditorSignIns,
  )
  /// What this extension tells a session about workspaces that just joined
  /// its workspace's link group, given those workspaces (`sdk/links`). The
  /// host asks only the extensions active in the recipient session's loaded
  /// composition, through `Daemon.linked_summaries`, so a session hears from
  /// an extension only while that extension runs there. The text stands on
  /// its own after the note's sentence; `""` adds nothing.
  LinkedSummaryPlugin(summary: fn(List(String)) -> String)
  /// Restricts this extension to the named host operating systems. On other
  /// platforms the extension is omitted during installation rather than
  /// quarantined.
  PlatformPlugin(platforms: List(Platform))
}

/// What a provider extension decides about a model on one of its saved
/// profiles, without resolving an upstream or reaching the network.
pub type ProfileModel {
  ProfileModel(
    /// The reasoning efforts a saved profile accepts for a model.
    /// `Some` replaces the
    /// catalog's list, and `Some([])` accepts none. `None` keeps the catalog's.
    efforts: fn(profiles.Provider, String) -> Option(List(types.Effort)),
    /// Whether history projected for the profile can be replayed to `model`.
    /// The error is the message a model switch is refused with.
    replay: fn(profiles.Provider, String, List(types.Input)) ->
      Result(Nil, String),
  )
}

/// One due occurrence of a scheduled prompt for `session`. `id` and `kind`
/// label the posted prompt. `next_at` is the occurrence's due time in seconds.
/// `advance(connection, now)` consumes this occurrence in the caller's
/// transaction: it moves a repeating schedule to its next time or removes a
/// one-time schedule. It returns False when another caller already advanced
/// or changed the occurrence.
pub type Due {
  Due(
    id: Int,
    session: String,
    kind: String,
    prompt: String,
    next_at: Int,
    advance: fn(sqlight.Connection, Int) -> Result(Bool, String),
  )
}

/// The times a `StatsPlugin` counts between, in milliseconds since the
/// epoch: from `since_ms`, up to but not including `until_ms`.
pub type StatsWindow {
  StatsWindow(since_ms: Int, until_ms: Int)
}

/// One count an extension reports for a window. `id` is stable within the
/// extension, such as `artifacts.created`; `label` is plain text a client
/// may show as is, such as "artifacts made".
pub type StatsFact {
  StatsFact(id: String, label: String, value: Int)
}

/// What the daemon asks of the extension that runs configured MCP servers.
/// Definitions and secrets are the saved JSON objects for one server.
pub type McpServers {
  McpServers(
    /// The configured server names, which an editor overlay may not reuse.
    names: fn() -> Result(List(String), String),
    /// Whether a server's definition and secrets are well formed. It
    /// resolves no environment references and starts nothing.
    validate: fn(String, Dynamic, Dynamic) -> Result(Nil, String),
    /// Starts an enabled server once and closes it. A disabled server, or
    /// one that asks for a sign-in, passes; one that does not open fails
    /// with why.
    check: fn(String, Dynamic, Dynamic) -> Result(Nil, mcp_check.Failure),
    /// Read names and enabled flags from this home for composition discovery.
    definitions: fn(String) -> Result(List(#(String, Bool)), String),
    /// Redact one saved definition and its secrets for the settings group.
    view: fn(Dynamic, Dynamic) -> Result(Dynamic, settings_view.Error),
    /// Merge a patch into the prior definition and secrets, without I/O.
    patch: fn(Dynamic, Dynamic, Dynamic) ->
      Result(
        #(Dict(String, Dynamic), Dict(String, Dynamic)),
        declared_settings.Refusal,
      ),
  )
}

/// Every migration has a `name`, unique across the daemon and stable forever:
/// a home records a breaking one under it, and a daemon that finds a name it
/// does not know refuses that home. Prefix it with the extension's name. When
/// a breaking migration, or its whole extension, is removed, its name moves to
/// `retired` in `albedo/records/storage/migrations`, so it stays known.
pub type Migration {
  /// Applied immediately after the owning extension creates its tables, in
  /// the same transaction as its record when it is breaking.
  SchemaMigration(
    name: String,
    compatibility: migration.Compatibility,
    apply: fn(sqlight.Connection) -> Result(Nil, String),
  )
  /// Applied after core data upgrades, with the same pre-upgrade backup path.
  /// Returns the number of rows rewritten for startup reporting.
  DataMigration(
    name: String,
    compatibility: migration.Compatibility,
    run: fn(DataMigrationContext) -> Result(Int, String),
  )
}

/// Context passed to a `DataMigration` runner.
pub type DataMigrationContext {
  DataMigrationContext(
    storage: storage.Storage,
    home: String,
    backup: String,
    origins: worktree.Origins,
    rename_migrated_choices: fn() -> Result(Int, String),
    /// The first transcript sequence of `session` at or after `seq`, or `None`
    /// when `session` has none. Runs on the caller's connection so a migration
    /// can check row ownership in its own transaction without naming core's
    /// `transcript` table or holding runtime `History` authority.
    transcript_seq_from: fn(sqlight.Connection, String, Int) ->
      Result(Option(Int), String),
  )
}

/// Admission policy enforced by daemon ingress before reading the body.
pub type Authorization {
  DaemonToken
  LocalAccess
  /// The service verifies the buffered body before admitting any work.
  SignedBody
}

/// Handles a buffered request below the extension's mount point. The live
/// request is available for streaming responses, not for reading the body.
pub type Service {
  Service(
    admission: fn(List(String), http.Method) -> Admission,
    handle: fn(
      Daemon,
      List(String),
      request.Request(BitArray),
      request.Request(mist.Connection),
    ) -> response.Response(mist.ResponseData),
  )
}

pub type Admission {
  Admission(authorization: Authorization, body_limit: Int)
  RelayAdmission(authorization: Authorization, body_limit: Int)
}

/// What a service can reach. It serves requests outside any session, so
/// upstreams resolve with the global extension selection.
pub type Daemon {
  Daemon(
    home: String,
    /// The daemon's inbox, for posting to sessions (`sdk/input`).
    inbox: input.Inbox,
    /// The upstream a saved profile resolves to for `model`, with `session`
    /// naming the conversation for providers that keep per-session identity.
    upstream: fn(String, String, String) -> Result(Upstream, String),
    /// Catalog model ids for a provider extension and endpoint.
    models: fn(String, Option(String)) -> List(String),
    /// A reader of the reasoning efforts each saved profile accepts for a
    /// model, using the decoded settings from the caller or reading them
    /// once when the caller has no snapshot.
    efforts: fn(Option(Dict(String, Dynamic))) ->
      fn(String, String) -> List(types.Effort),
    /// A reader of what the cached catalogs know of each saved profile's
    /// model, taking settings the way `efforts` does. `None` when no catalog
    /// knows the model.
    model_info: fn(Option(Dict(String, Dynamic))) ->
      fn(String, String) -> Option(ModelInfo),
    /// Whether a saved profile can run a session (`chats`).
    chats: fn(profiles.Provider) -> Bool,
    sessions: fn() -> Result(List(session_info.Info), String),
    searches: fn() -> Result(List(web_search.Provider), String),
    /// The saved profiles that score lines or embed texts (`finders`).
    finders: fn() -> Result(retrieval.Finders, String),
    /// Announce committed changes to clients. This does not write feature state.
    invalidate: fn(List(String), List(String), Bool) -> Nil,
    /// Record a transcript note that `what` (the second argument) arrived here
    /// after the session (the first) moved to another daemon. Does nothing for
    /// a session with no move record. Note-write failures are logged.
    tell_refused: fn(String, String) -> Nil,
    /// The destination of a moved session. A failed lookup returns its error.
    moved_host: fn(String) -> Result(Option(String), String),
    /// The command context of the session the argument names, for services
    /// that act on a session their request names. Its state calls serialize
    /// through that session's actor and answer "session unavailable" when the
    /// session has no actor here.
    session_state: fn(String) -> command.Context,
    /// The daemon's session coordinator. Pass it to the typed
    /// `sdk/session_control` functions.
    control: session_control.Control,
    /// Read the webhook intake listener's port now, as
    /// `Preparation.intake_port` does.
    intake_port: fn() -> Result(Int, Nil),
    /// Sessions' job books and their jobs' output (`sdk/kernel.Jobs`). Read
    /// one inside the `command.KernelRead` of the session it names, with the
    /// kernel that operation hands over.
    kernel_jobs: kernel.Jobs,
    /// The hosts workspaces live on, reached over ssh (`sdk/hosts`).
    hosts: hosts.Hosts,
    /// The worktree origins linked workspace groups read (`sdk/links`).
    origins: worktree.Origins,
    /// The host's worktree service over the providers enabled for the session
    /// the argument names, as `host.Context.worktrees` is for its own.
    worktrees: fn(String) -> Result(worktree.Worktrees, String),
    /// What each recipient hears about the workspaces that just joined its
    /// link group, by session: the `LinkedSummaryPlugin`s active in its loaded
    /// composition, in registry order. The host reads every recipient's
    /// plugins in one runtime call, then runs every plugin side by side under
    /// a guardian, so a plugin that crashes, or whose linked process dies,
    /// costs only its own answer. It collects answers for a few seconds
    /// after the read and then stops the plugins still running; that is a
    /// collection deadline, not a bound on the whole call. A plugin that fails
    /// or misses it is left out and logged, and an empty answer is dropped. A
    /// recipient hears nothing from an extension disabled there, or
    /// quarantined because it failed to load or prepare, and nothing at all
    /// when it has no composition loaded, whose next preparation reads the new
    /// group, or when the runtime read is refused or times out. A recipient
    /// missing from the answer hears nothing.
    linked_summaries: fn(List(LinkedRecipient)) -> Dict(String, List(String)),
    /// The local agents an extension's relay may drive, when the acp
    /// extension is enabled.
    local_agents: fn() -> Result(local_agent.Agents, String),
    /// The store scoped to the extension whose service handles the request.
    /// `service` sets it before calling the handler.
    storage: storage.Storage,
  )
}

/// A session the links extension tells that `joined` joined its
/// workspace's link group (`Daemon.linked_summaries`).
pub type LinkedRecipient {
  LinkedRecipient(session: String, joined: List(String))
}

pub type Extension {
  Extension(
    name: String,
    description: String,
    /// The extensions this one needs enabled beside it. Every session has the
    /// python tool, its kernel and their bindings, which are the harness's,
    /// not an extension's, so never list `python`.
    requires: List(String),
    plugins: List(Plugin),
    /// Creates or upgrades the extension's tables when it is installed. It
    /// runs inside the installation transaction, before any startup callback.
    initialise: fn(Setup) -> Result(Nil, String),
    /// The tables this extension creates, reads, and writes. The host scopes
    /// the extension's `storage.Storage` handle to them, and the table
    /// ownership lint checks the extension's SQL against them. Declare them
    /// in a `pub const tables` in the extension's directory and pass that
    /// constant here (robot-docs/extensions.md). The extension's SQL names
    /// no other table: it reads and changes core tables through typed core
    /// and SDK operations that take its handle.
    tables: List(String),
    /// The host capabilities this extension's code uses (`sdk/capability`).
    /// The host replaces each capability it does not declare with a denying
    /// stand-in in every context it passes the extension, and the
    /// `albedo_extension_capability` lint checks the extension's field reads
    /// against it. Declare them in a constant in the extension's directory
    /// and pass that constant here, or `[]`. Each extension in a directory
    /// passes its own.
    uses: List(Capability),
  )
}

/// What an extension's initialiser receives when it is installed.
pub type Setup {
  Setup(
    /// The daemon's inbox. An extension whose tables refer to the inbox's
    /// calls `inbox.initialise(storage)` first, and one that moves old rows
    /// into the inbox posts them with `inbox.post_in`.
    inbox: input.Inbox,
    /// The store scoped to the extension being installed.
    storage: storage.Storage,
  )
}

pub type Summary {
  Summary(
    name: String,
    description: String,
    enabled: Bool,
    /// The session has its own choice for this extension; otherwise it
    /// follows the global default.
    overridden: Bool,
    /// What sessions without their own choice get.
    global_enabled: Bool,
    context: Bool,
    tools: List(String),
    python_modules: List(String),
    requires: List(String),
    plugins: List(String),
    /// Why the daemon will not run this extension, when it quarantined it.
    quarantined: Option(String),
  )
}

/// An installed extension the daemon will not run, with the reason. No
/// session selects it; it is listed so the failure is visible.
pub type Quarantined {
  Quarantined(name: String, description: String, reason: String)
}

/// The initialiser of an extension that keeps no tables.
pub fn no_initialise(_setup: Setup) -> Result(Nil, String) {
  Ok(Nil)
}

/// The initialiser of an extension whose tables need only its own scoped
/// store.
pub fn storage_initialise(
  initialise: fn(storage.Storage) -> Result(Nil, String),
) -> fn(Setup) -> Result(Nil, String) {
  fn(setup: Setup) { initialise(setup.storage) }
}

/// Installs an extension's schema using its generated connection callback.
pub fn schema_initialise(
  initialise: fn(sqlight.Connection) -> Result(Nil, String),
) -> fn(Setup) -> Result(Nil, String) {
  fn(setup: Setup) { storage.query(setup.storage, initialise) }
}

/// Registers a Marmot column batch whose added names need no backfill.
pub fn column_migration(
  name: String,
  compatibility: migration.Compatibility,
  apply: fn(sqlight.Connection) -> Result(List(String), String),
) -> Migration {
  SchemaMigration(name, compatibility, fn(db) {
    apply(db) |> result.replace(Nil)
  })
}

/// Move every session's own choice of the extension named `former` to
/// `name`, for an extension that was renamed. A session that already chose
/// `name` keeps that choice, and its choice of `former` is dropped. Answers
/// how many sessions' choices moved. Once renamed, nothing matches, so it is
/// safe to run again.
pub fn rename_session_choices(
  ledger: storage.Storage,
  former: String,
  name: String,
) -> Result(Int, String) {
  use _ <- result.try(storage.require_host(
    ledger,
    "extension.rename_session_choices",
  ))
  case former != "" && name != "" && former != name {
    False ->
      Error(
        storage.extension(ledger)
        <> " cannot rename session choices from "
        <> former
        <> " to "
        <> name,
      )
    True ->
      storage.query(ledger, fn(db) {
        store.transaction(db, fn() {
          use renamed <- result.try(extension_sql.rename_session_choices(
            db:,
            new_name: name,
            former:,
          ))
          use _ <- result.try(extension_sql.delete_former_session_choices(
            db:,
            former:,
          ))
          Ok(list.length(renamed))
        })
      })
  }
}

/// The handle the host gives `extension`: the shared store scoped to its
/// name and declared tables, granted the owners its `FeaturePlugin`s name,
/// and limited to the capabilities it declares in `uses`, which the SDK
/// functions `capability.functions` lists check. Contexts the host builds
/// before it knows which extension receives them are rescoped with this
/// before the call.
pub fn storage_of(
  extension: Extension,
  ledger: store.Store,
) -> storage.Storage {
  storage.new(ledger, extension.name, extension.tables)
  |> storage.grant(
    list.filter_map(extension.plugins, fn(plugin) {
      case plugin {
        FeaturePlugin(owner) -> Ok(owner)
        _ -> Error(Nil)
      }
    }),
  )
  |> storage.declare(extension.uses)
}

/// `storage_of` bound to `session`, for a context or callback that works
/// for that session: its `capability.session_functions` reads of that
/// session need no capability (`storage.bind`).
pub fn session_storage_of(
  extension: Extension,
  ledger: store.Store,
  session: String,
) -> storage.Storage {
  storage_of(extension, ledger) |> storage.bind(session)
}

/// The handle a host context carries before the host knows which extension
/// receives it: no extension, no tables, and every capability, as
/// `storage.host`. The host replaces it with `storage_of` before an
/// extension's callback runs.
pub fn unscoped(ledger: store.Store) -> storage.Storage {
  storage.host(ledger)
}

/// Host only. Run `tool` with the extension's storage handle bound to the
/// session in the tool context, as `scoped` does for a contribution.
pub fn scoped_tool(
  tool: Tool,
  extension: Extension,
  ledger: store.Store,
) -> Tool {
  bind_tool(tool, storage_of(extension, ledger))
}

fn bind_tool(tool: Tool, scope: storage.Storage) -> Tool {
  Tool(
    ..tool,
    invoke: fn(context: Context, arguments) {
      let storage = storage.bind(scope, context.session)
      tool.invoke(Context(..context, storage:), arguments)
    },
    recover: fn(context: Context) {
      let storage = storage.bind(scope, context.session)
      tool.recover(Context(..context, storage:))
    },
  )
}

/// A contribution of `extension` whose tools and routes see its storage
/// handle, bound to their context's session, as their context's `storage`,
/// and whose routes see the capabilities it does not declare denied
/// (`gate_host`). `scoped_commands` binds its commands. The composition
/// applies it to each extension's contributions, so one shared host context
/// reaches each route with its own extension's handle and capabilities.
pub fn scoped(
  value: Managed,
  extension: Extension,
  ledger: store.Store,
) -> Managed {
  let scope = storage_of(extension, ledger)
  Managed(
    ..value,
    tools: list.map(value.tools, bind_tool(_, scope)),
    routes: list.map(value.routes, fn(route) {
      let #(namespace, handle) = route
      #(namespace, fn(context: host.Context, method, arguments) {
        let storage = storage.bind(scope, context.session)
        let context =
          gate_host(
            host.Context(
              ..context,
              peers: peers.scope(context.peers, extension.name),
              storage:,
            ),
            extension,
          )
        handle(context, method, arguments)
      })
    }),
  )
}

/// `value`'s commands as the host runs them for `extension`: each call's
/// `command.Invocation` carries the extension's handle, bound to the
/// session of the `command.Context` the host runs it with, as `scoped`
/// gives its tools and routes theirs, and the host's `selection` and
/// `invalidate`, denied unless `extension` declares `Selection` and
/// `Invalidate`.
pub fn scoped_commands(
  value: Managed,
  extension: Extension,
  ledger: store.Store,
  selection: selection.Selection,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
) -> List(command.Command(command.Context)) {
  let scope = storage_of(extension, ledger)
  list.map(
    value.commands,
    command.bind(_, fn(context: command.Context) {
      gate_invocation(
        command.Invocation(
          context.state,
          context.session,
          storage.bind(scope, context.session),
          selection,
          invalidate,
          context.intake_port,
        ),
        extension,
      )
    }),
  )
}

/// The context a hook of `extension` is asked with in `session`: the
/// session, the workspace it loaded, and the extension's handle bound to
/// it, as `scoped` gives its tools, routes, and commands. The host builds
/// it when it asks, so no hook holds a handle.
pub fn hook_context(
  extension: Extension,
  ledger: store.Store,
  session: String,
  workspace: String,
) -> hook.Context {
  hook.Context(
    session,
    workspace,
    storage.bind(storage_of(extension, ledger), session),
  )
}

/// Whether `extension` declares `wanted` in its `uses`.
fn declares(extension: Extension, wanted: Capability) -> Bool {
  list.contains(extension.uses, wanted)
}

/// `value` when `extension` declares `wanted`, and otherwise what `denied`
/// builds from the refusal its operations answer. The refusal is logged the
/// first time a denied operation runs, not when the stand-in is built.
fn gate(
  extension: Extension,
  wanted: Capability,
  value: a,
  denied: fn(fn() -> String) -> a,
) -> a {
  use <- bool.guard(when: declares(extension, wanted), return: value)
  denied(fn() { capability.refusal(extension.name, wanted) })
}

/// `context` with every capability `extension` does not declare replaced by
/// a denying stand-in. Operations that answer a `Result` answer the refusal.
/// `searches` and `imagegens` have no failing path, so a denied `Providers`
/// empties them, and nothing is logged for it.
pub fn gate_host(context: host.Context, extension: Extension) -> host.Context {
  let providers = declares(extension, capability.Providers)
  host.Context(
    ..context,
    intake_port: gated_port(extension, context.intake_port),
    inbox: gated_inbox(extension, context.inbox),
    letters: gated_letters(extension, context.letters),
    searches: case providers {
      True -> context.searches
      False -> []
    },
    finders: {
      use refusal <- gate(extension, capability.Providers, context.finders)
      fn() { Error(refusal()) }
    },
    worktrees: gated_worktrees(extension, context.worktrees),
    imagegens: case providers {
      True -> context.imagegens
      False -> []
    },
    read_shell_output: gate(
      extension,
      capability.ShellOutput,
      context.read_shell_output,
      refused_three,
    ),
    stage_media: {
      use refusal <- gate(extension, capability.CellMedia, context.stage_media)
      fn(_, _) { Error(refusal()) }
    },
    send_mail: gate(
      extension,
      capability.Mail,
      context.send_mail,
      refused_three,
    ),
    ask_moved: gate(
      extension,
      capability.Remote,
      context.ask_moved,
      refused_three,
    ),
    correspondents: {
      use refusal <- gate(extension, capability.Remote, context.correspondents)
      fn(_, _) { Error(refusal()) }
    },
    session_state: gated_state(extension, context.session_state),
    control: gated_control(extension, context.control),
    // `recorded` answers every session's kernels, so it needs `Sessions`
    // as well, as `capability.fields` lists.
    kernel_resources: gated_context_kernel_resources(extension, context),
    peers: gated_peers(extension, context.peers),
    invalidate: gated_invalidate(extension, context.invalidate),
  )
}

fn gated_context_kernel_resources(
  extension: Extension,
  context: host.Context,
) -> kernel.Resources {
  let sessions = {
    use refusal <- gate(
      extension,
      capability.Sessions,
      context.kernel_resources,
    )
    kernel.Resources(recorded: fn(_) { Error(refusal()) })
  }
  use refusal <- gate(extension, capability.KernelResources, sessions)
  kernel.Resources(recorded: fn(_) { Error(refusal()) })
}

fn refused_three(refusal: fn() -> String) -> fn(a, b, c) -> Result(d, String) {
  fn(_, _, _) { Error(refusal()) }
}

/// `daemon` with every capability `extension` does not declare replaced by
/// a denying stand-in. `sessions` and `moved_host` return the refusal as an
/// error. `models`, `efforts`, and `linked_summaries` answer empty collections.
/// `invalidate` and `tell_refused` do nothing. `model_info` answers `None`,
/// and `chats` answers False. Each logs the refusal.
pub fn gate_daemon(daemon: Daemon, extension: Extension) -> Daemon {
  Daemon(
    ..daemon,
    inbox: gated_inbox(extension, daemon.inbox),
    local_agents: {
      use refusal <- gate(
        extension,
        capability.LocalAgents,
        daemon.local_agents,
      )
      fn() { Error(refusal()) }
    },
    upstream: gate(
      extension,
      capability.Upstream,
      daemon.upstream,
      refused_three,
    ),
    models: {
      use refusal <- gate(extension, capability.Models, daemon.models)
      fn(_, _) {
        let _logged = refusal()
        []
      }
    },
    efforts: gated_daemon_efforts(extension, daemon),
    model_info: {
      use refusal <- gate(extension, capability.Models, daemon.model_info)
      fn(_) {
        fn(_, _) {
          let _logged = refusal()
          None
        }
      }
    },
    chats: {
      use refusal <- gate(extension, capability.Models, daemon.chats)
      fn(_) {
        let _logged = refusal()
        False
      }
    },
    sessions: gated_daemon_sessions(extension, daemon),
    searches: {
      use refusal <- gate(extension, capability.Providers, daemon.searches)
      fn() { Error(refusal()) }
    },
    finders: {
      use refusal <- gate(extension, capability.Providers, daemon.finders)
      fn() { Error(refusal()) }
    },
    invalidate: gated_invalidate(extension, daemon.invalidate),
    tell_refused: {
      use refusal <- gate(extension, capability.Remote, daemon.tell_refused)
      fn(_, _) {
        let _logged = refusal()
        Nil
      }
    },
    moved_host: {
      use refusal <- gate(extension, capability.Remote, daemon.moved_host)
      fn(_) { Error(refusal()) }
    },
    session_state: gated_daemon_session_state(extension, daemon),
    control: gated_control(extension, daemon.control),
    intake_port: gated_port(extension, daemon.intake_port),
    kernel_jobs: gated_daemon_kernel_jobs(extension, daemon),
    hosts: gated_hosts(extension, daemon.hosts),
    worktrees: gated_daemon_worktrees(extension, daemon),
    linked_summaries: gated_daemon_linked_summaries(extension, daemon),
  )
}

fn gated_daemon_session_state(
  extension: Extension,
  daemon: Daemon,
) -> fn(String) -> command.Context {
  use refusal <- gate(extension, capability.SessionState, fn(session) {
    let state = daemon.session_state(session)
    let state = case
      list.all(capability.state_operations(), declares(extension, _))
    {
      True -> state
      False -> ruled_state(state, daemon.storage)
    }
    command.Context(
      ..state,
      intake_port: gated_port(extension, state.intake_port),
    )
  })
  fn(session) {
    command.Context(
      state: fn(_) { Error(command.Other(refusal())) },
      session:,
      intake_port: gated_port(extension, daemon.intake_port),
    )
  }
}

fn gated_daemon_kernel_jobs(
  extension: Extension,
  daemon: Daemon,
) -> kernel.Jobs {
  use refusal <- gate(extension, capability.KernelJobs, daemon.kernel_jobs)
  kernel.Jobs(
    list: fn(_, _) { Error(kernel.Unavailable(refusal())) },
    read: fn(_, _, _, _, _) { Error(kernel.Unavailable(refusal())) },
  )
}

fn gated_daemon_efforts(
  extension: Extension,
  daemon: Daemon,
) -> fn(Option(Dict(String, Dynamic))) ->
  fn(String, String) -> List(types.Effort) {
  use refusal <- gate(extension, capability.Models, daemon.efforts)
  fn(_) {
    fn(_, _) {
      let _logged = refusal()
      []
    }
  }
}

fn gated_daemon_linked_summaries(
  extension: Extension,
  daemon: Daemon,
) -> fn(List(LinkedRecipient)) -> Dict(String, List(String)) {
  use refusal <- gate(extension, capability.Sessions, daemon.linked_summaries)
  fn(_) {
    let _logged = refusal()
    dict.new()
  }
}

fn gated_daemon_sessions(
  extension: Extension,
  daemon: Daemon,
) -> fn() -> Result(List(session_info.Info), String) {
  use refusal <- gate(extension, capability.Sessions, daemon.sessions)
  fn() { Error(refusal()) }
}

/// `preparation` with every capability `extension` does not declare
/// replaced by a denying stand-in.
pub fn gate_preparation(
  preparation: Preparation,
  extension: Extension,
) -> Preparation {
  Preparation(
    ..preparation,
    letters: gated_letters(extension, preparation.letters),
    editor_overlay: {
      use refusal <- gate(
        extension,
        capability.EditorOverlay,
        preparation.editor_overlay,
      )
      fn() { Error(refusal()) }
    },
    intake_port: gated_port(extension, preparation.intake_port),
    hosts: gated_hosts(extension, preparation.hosts),
    worktrees: gated_worktrees(extension, preparation.worktrees),
  )
}

/// `worktrees` unless `extension` declares both `Worktrees` and `Sessions`,
/// as `capability.fields` lists: a worktree names the session that works in
/// it. Otherwise every operation answers the refusal, and the reads that
/// answer an `Option` answer `None`.
fn gated_worktrees(
  extension: Extension,
  worktrees: worktree.Worktrees,
) -> worktree.Worktrees {
  let sessions = {
    use refusal <- gate(extension, capability.Sessions, worktrees)
    refused_worktrees(refusal)
  }
  use refusal <- gate(extension, capability.Worktrees, sessions)
  refused_worktrees(refusal)
}

fn gated_daemon_worktrees(
  extension: Extension,
  daemon: Daemon,
) -> fn(String) -> Result(worktree.Worktrees, String) {
  let sessions = {
    use refusal <- gate(extension, capability.Sessions, daemon.worktrees)
    fn(_) { Error(refusal()) }
  }
  use refusal <- gate(extension, capability.Worktrees, sessions)
  fn(_) { Error(refusal()) }
}

fn refused_worktrees(refusal: fn() -> String) -> worktree.Worktrees {
  worktree.Worktrees(
    create: fn(_, _) { Error(refusal()) },
    create_for_agent: fn(_, _, _, _) { Error(refusal()) },
    attach_session: fn(_, _, _) { Error(refusal()) },
    get: fn(_, _, _) { Error(refusal()) },
    for_session: fn(_, _, _) {
      let _logged = refusal()
      None
    },
    for_sessions: fn(_, _) {
      let _logged = refusal()
      dict.new()
    },
    list: fn(_, _, _, _) { Error(refusal()) },
    remove: fn(_, _, _, _) { Error(refusal()) },
    running_occupant: fn(_, _) {
      let _logged = refusal()
      None
    },
  )
}

/// `reach` unless `extension` declares `Hosts`: then a host observes as
/// unreachable with the refusal as its detail, and a folder check or a
/// workspace resolution answers the refusal.
fn gated_hosts(extension: Extension, reach: hosts.Hosts) -> hosts.Hosts {
  use refusal <- gate(extension, capability.Hosts, reach)
  hosts.Hosts(
    observe: fn(target, _) {
      hosts.Observation(
        target:,
        state: "unreachable",
        detail: Some(refusal()),
        host: None,
        control: None,
        step: None,
      )
    },
    exists: fn(_, _) { Error(hosts.Unreachable(refusal())) },
    workspace: fn(_) { Error(location.Unavailable(refusal())) },
  )
}

/// `setup` with its inbox denied unless `extension` declares `Inbox`.
pub fn gate_setup(setup: Setup, extension: Extension) -> Setup {
  Setup(..setup, inbox: gated_inbox(extension, setup.inbox))
}

/// `context` with `intake_url` answering `None` unless `extension` declares
/// `Intake`.
pub fn gate_bindings(
  context: transfer.BindingsContext,
  extension: Extension,
) -> transfer.BindingsContext {
  transfer.BindingsContext(..context, intake_url: {
    use refusal <- gate(extension, capability.Intake, context.intake_url)
    fn(_) {
      let _logged = refusal()
      None
    }
  })
}

/// `context` with its inbox denied unless `extension` declares `Inbox`.
pub fn gate_activation(
  context: transfer.Activation,
  extension: Extension,
) -> transfer.Activation {
  transfer.Activation(..context, inbox: gated_inbox(extension, context.inbox))
}

/// `invocation` with its `selection` and `invalidate` denied unless
/// `extension` declares `Selection` and `Invalidate`.
pub fn gate_invocation(
  invocation: command.Invocation,
  extension: Extension,
) -> command.Invocation {
  command.Invocation(
    ..invocation,
    intake_port: gated_port(extension, invocation.intake_port),
    selection: gated_selection(extension, invocation.selection),
    invalidate: gated_invalidate(extension, invocation.invalidate),
  )
}

/// `startup` with its inbox, `invalidate`, `selection`, `peers`,
/// `kernel_events`, and `editor_servers` denied unless `extension` declares
/// them.
pub fn gate_startup(startup: Startup, extension: Extension) -> Startup {
  Startup(
    ..startup,
    inbox: gated_inbox(extension, startup.inbox),
    invalidate: gated_invalidate(extension, startup.invalidate),
    selection: gated_selection(extension, startup.selection),
    peers: gated_peers(extension, startup.peers),
    kernel_events: gated_events(extension, startup.kernel_events),
    editor_servers: gated_editor_servers(extension, startup.editor_servers),
  )
}

/// `servers` unless `extension` declares both `EditorOverlay` and
/// `Sessions`: it names any session. Otherwise every read answers None.
fn gated_editor_servers(
  extension: Extension,
  servers: editor_mcp.Servers,
) -> editor_mcp.Servers {
  let sessions = {
    use refusal <- gate(extension, capability.Sessions, servers)
    fn(_) {
      let _logged = refusal()
      None
    }
  }
  use refusal <- gate(extension, capability.EditorOverlay, sessions)
  fn(_) {
    let _logged = refusal()
    None
  }
}

fn gated_peers(extension: Extension, value: peers.Peers) -> peers.Peers {
  use refusal <- gate(extension, capability.Providers, value)
  peers.denied(refusal)
}

/// `events` unless `extension` declares both `KernelEvents` and `Sessions`,
/// as `capability.fields` lists: `post` names any session's kernel. Otherwise
/// every post answers the refusal.
fn gated_events(extension: Extension, events: kernel.Events) -> kernel.Events {
  let sessions = {
    use refusal <- gate(extension, capability.Sessions, events)
    kernel.Events(post: fn(_, _, _) { Error(refusal()) })
  }
  use refusal <- gate(extension, capability.KernelEvents, sessions)
  kernel.Events(post: fn(_, _, _) { Error(refusal()) })
}

/// `selection` unless `extension` declares `Selection`: then
/// `enabled_by_default` answers `False` and `raised_caps` an empty list,
/// and `raise_cap` answers the refusal.
fn gated_selection(
  extension: Extension,
  selection: selection.Selection,
) -> selection.Selection {
  use refusal <- gate(extension, capability.Selection, selection)
  selection.Selection(
    enabled_by_default: fn(_) {
      let _logged = refusal()
      False
    },
    session_allows: fn(_, _, _) {
      let _logged = refusal()
      False
    },
    raised_caps: fn() {
      let _logged = refusal()
      []
    },
    raise_cap: fn(_, _) { Error(refusal()) },
  )
}

fn gated_inbox(extension: Extension, inbox: input.Inbox) -> input.Inbox {
  use refusal <- gate(extension, capability.Inbox, inbox)
  input.Inbox(
    initialise: fn(_) { Error(refusal()) },
    post: fn(_, _) { Error(input.Failed(refusal())) },
    post_in: fn(_, _) { Error(input.Failed(refusal())) },
    post_image_event_in: fn(_, _) { Error(input.Failed(refusal())) },
    defer_events_in: fn(_, _, _, _) { Error(refusal()) },
    withdraw: fn(_, _, _) { Error(refusal()) },
    waiting: fn(_, _, _) { Error(refusal()) },
  )
}

fn gated_letters(extension: Extension, letters: mail.Letters) -> mail.Letters {
  use refusal <- gate(extension, capability.Mail, letters)
  mail.Letters(
    owed_requesters: fn(_, _) { Error(refusal()) },
    owes_reply: fn(_, _, _) { Error(refusal()) },
    crossed: fn(_, _, _) { Error(refusal()) },
    open_json: fn(_, _) { Error(refusal()) },
  )
}

/// `state` with the session rule applied to the operations
/// `command.other_session_needs` gives a capability: `handle` runs one on
/// the session `state` serves only when it is bound to that session or its
/// extension declares that capability, as for the SDK reads. An operation
/// whose `capability.session_functions` listing disagrees is refused, so a
/// table that falls behind the classification fails closed.
fn ruled_state(
  state: command.Context,
  handle: storage.Storage,
) -> command.Context {
  command.Context(..state, state: fn(op) {
    let name = command.operation_name(op)
    case
      command.other_session_needs(op),
      capability.of_session_function(command_module, name)
    {
      None, Error(Nil) -> state.state(op)
      Some(wanted), Ok(listed) if wanted == listed ->
        storage.permit_session(handle, command_module, name, state.session)
        |> result.map_error(command.Other)
        |> result.try(fn(_) { state.state(op) })
      _, _ ->
        Error(command.Other(
          "command."
          <> name
          <> " is classified differently by command.other_session_needs and capability.session_functions",
        ))
    }
  })
}

/// The module `capability.session_functions` names `command.StateOp`s by.
const command_module = "albedo_sdk/command"

fn gated_state(
  extension: Extension,
  state: command.Context,
) -> command.Context {
  let state =
    command.Context(
      ..state,
      intake_port: gated_port(extension, state.intake_port),
    )
  use refusal <- gate(extension, capability.SessionState, state)
  command.Context(..state, state: fn(_) { Error(command.Other(refusal())) })
}

fn gated_control(
  extension: Extension,
  control: session_control.Control,
) -> session_control.Control {
  use refusal <- gate(extension, capability.SessionControl, control)
  fn(_) { Error(refusal()) }
}

fn gated_port(
  extension: Extension,
  port: fn() -> Result(Int, Nil),
) -> fn() -> Result(Int, Nil) {
  use refusal <- gate(extension, capability.Intake, port)
  fn() {
    let _logged = refusal()
    Error(Nil)
  }
}

fn gated_invalidate(
  extension: Extension,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
) -> fn(List(String), List(String), Bool) -> Nil {
  use refusal <- gate(extension, capability.Invalidate, invalidate)
  fn(_, _, _) {
    let _logged = refusal()
    Nil
  }
}

/// Declare an extension that loads one shipped Python module and instructions.
/// The module loads into the kernel every session has. `requires` names
/// extension dependencies. This allocates no resources and registers no host
/// routes or direct model tools.
pub fn python_module(
  name: String,
  description: String,
  module: String,
  instructions: String,
  requires: List(String),
) -> Extension {
  Extension(
    name,
    description,
    requires,
    [
      ToolPlugin(
        ToolContribution(
          ..empty_tool_contribution,
          instructions:,
          python_modules: [module],
        ),
      ),
    ],
    no_initialise,
    tables: [],
    uses: [],
  )
}

/// A Python module with a settings section and its host route. Register the
/// settings and route before loading the module's own contribution.
pub fn configured_python_module(
  name: String,
  description: String,
  module: String,
  instructions: String,
  requires: List(String),
  declaration: settings.Declaration,
  routes: List(Route),
) -> Extension {
  let python = python_module(name, description, module, instructions, requires)
  Extension(..python, plugins: [
    SettingsPlugin(declaration),
    ToolPlugin(ToolContribution(..empty_tool_contribution, routes:)),
    ..python.plugins
  ])
}

/// Whether `extension` runs on `host`: extensions with no `PlatformPlugin`
/// run on every platform; otherwise every declared `PlatformPlugin` must
/// include `host`.
pub fn supports_platform(extension: Extension, host: Option(Platform)) -> Bool {
  let constraints =
    list.filter_map(extension.plugins, fn(plugin) {
      case plugin {
        PlatformPlugin(platforms) -> Ok(platforms)
        _ -> Error(Nil)
      }
    })
  platform.allows(constraints, host)
}

/// Install every extension supported on this host platform, quarantining each
/// one the daemon cannot run: a blank or repeated name, a missing requirement,
/// an initialiser that fails or raises, or a default selection it makes
/// invalid. The daemon starts on the rest; only storage the host owns stops it.
/// `reserved` names what no extension may take: the settings sections the
/// daemon declares itself and the harness base's owner name. Each
/// `StartupPlugin` receives `host`.
pub fn install(
  installed: List(Extension),
  default_enabled: List(String),
  reserved: List(String),
  host: Startup,
) -> Result(#(List(Extension), List(Quarantined)), String) {
  install_for_platform(
    installed,
    default_enabled,
    reserved,
    host,
    platform.current(),
  )
}

/// `install` evaluated against an explicit host `platform`, omitting
/// extensions whose `PlatformPlugin` excludes `platform` without quarantining
/// them.
pub fn install_for_platform(
  installed: List(Extension),
  default_enabled: List(String),
  reserved: List(String),
  host: Startup,
  current: Option(Platform),
) -> Result(#(List(Extension), List(Quarantined)), String) {
  use _ <- result.try(storage.require_host(host.storage, "extension.install"))
  let installed = list.filter(installed, supports_platform(_, current))
  let ledger = storage.ledger(host.storage)
  use #(installed, rejected) <- result.try(
    store.initialise(ledger, fn() {
      use _ <- result.try(store.query(
        ledger,
        extension_sql.create_session_extensions,
      ))
      let #(installed, unnamed) = distinctly_named(installed, reserved)
      let #(installed, unstarted) = started(installed, ledger, host.inbox)
      let #(installed, unmet) = satisfied(installed)
      let #(installed, conflicting) = agreeable(installed, default_enabled)
      let #(installed, dependents) = satisfied(installed)
      Ok(#(
        installed,
        list.flatten([unnamed, unstarted, unmet, conflicting, dependents]),
      ))
    }),
  )
  // Publish the defaults once the schema has committed, and before any
  // startup plugin starts delivering: their writer transactions read them
  // from SQLite. Publishing takes the settings lock, which is never taken
  // inside an open write transaction.
  use _ <- result.map(
    grants.publish(ledger, settings.home(), fn() {
      installed
      |> list.map(fn(extension) { extension.name })
      |> list.filter(host.selection.enabled_by_default)
    }),
  )
  let #(installed, failed) =
    list.fold(installed, #([], []), fn(state, extension) {
      let #(kept, rejected) = state
      let host =
        gate_startup(
          Startup(
            ..host,
            peers: peers.scope(host.peers, extension.name),
            storage: storage_of(extension, ledger),
          ),
          extension,
        )
      case albedo_protect.guarded(fn() { run_startups(extension, host) }) {
        Ok(plugins) -> #([Extension(..extension, plugins:), ..kept], rejected)
        Error(reason) -> #(kept, [quarantined(extension, reason), ..rejected])
      }
    })
  let #(installed, failed) = #(list.reverse(installed), list.reverse(failed))
  let #(installed, dependents) = satisfied(installed)
  let #(installed, conflicting) = agreeable(installed, default_enabled)
  let #(installed, cascaded) = satisfied(installed)
  peers.retain(host.peers, list.map(installed, fn(item) { item.name }))
  #(
    installed,
    list.flatten([rejected, failed, dependents, conflicting, cascaded]),
  )
}

/// The extension's plugins with each startup's returned plugins after it.
fn run_startups(
  extension: Extension,
  host: Startup,
) -> Result(List(Plugin), String) {
  list.try_map(extension.plugins, fn(plugin) {
    case plugin {
      StartupPlugin(start) -> {
        use started <- result.map(
          startup.measure("startup " <> extension.name, fn() { start(host) }),
        )
        [plugin, ..list.map(started, started_plugin)]
      }
      _ -> Ok([plugin])
    }
  })
  |> result.map(list.flatten)
}

/// The plugin a startup's returned contribution joins its extension as.
fn started_plugin(started: Started) -> Plugin {
  case started {
    StartedTool(contribution) -> ToolPlugin(contribution)
    StartedCommand(commands) -> CommandPlugin(commands)
    StartedOwnedManaged(prepare) -> OwnedManagedPlugin(prepare)
    StartedManaged(prepare) -> ManagedPlugin(prepare)
    StartedService(service) -> ServicePlugin(service)
    StartedTransfer(adapter) -> TransferPlugin(adapter)
    StartedHook(hook, calls) -> HookPlugin(hook, calls)
  }
}

fn quarantined(extension: Extension, reason: String) -> Quarantined {
  Quarantined(extension.name, extension.description, reason)
}

/// Split `installed` in order: each extension `check` accepts is kept, and
/// each one it refuses is quarantined with the reason it gave. `check` sees
/// what has been kept so far, since a conflict is with an earlier one.
fn sift(
  installed: List(Extension),
  check: fn(List(Extension), Extension) -> Result(Nil, String),
) -> #(List(Extension), List(Quarantined)) {
  let #(kept, rejected) =
    list.fold(installed, #([], []), fn(state, extension) {
      let #(kept, rejected) = state
      case check(kept, extension) {
        Ok(_) -> #([extension, ..kept], rejected)
        Error(reason) -> #(kept, [quarantined(extension, reason), ..rejected])
      }
    })
  #(list.reverse(kept), list.reverse(rejected))
}

/// Extensions with a name of their own, and the ones whose name is blank,
/// already taken by an earlier one, or `reserved` by the daemon: its own
/// settings sections and the harness base's owner name.
fn distinctly_named(
  installed: List(Extension),
  reserved: List(String),
) -> #(List(Extension), List(Quarantined)) {
  sift(installed, fn(kept, extension) {
    let taken =
      list.any(kept, fn(other: Extension) { other.name == extension.name })
    case
      string.trim(extension.name),
      taken,
      list.contains(reserved, extension.name)
    {
      "", _, _ -> Error("its name is blank")
      _, True, _ -> Error("another installed extension has this name")
      _, _, True -> Error("the daemon reserves this name")
      _, False, False -> Ok(Nil)
    }
  })
}

/// Extensions whose tables and schema upgrades are in place, and the ones
/// whose initialiser failed or raised.
fn started(
  installed: List(Extension),
  ledger: store.Store,
  inbox: input.Inbox,
) -> #(List(Extension), List(Quarantined)) {
  sift(installed, fn(_, extension) {
    let setup =
      gate_setup(Setup(inbox, storage_of(extension, ledger)), extension)
    store.initialise(ledger, fn() {
      use _ <- result.try(settings_declared(extension))
      use _ <- result.try(
        list.try_each(extension.plugins, fn(plugin) {
          case plugin {
            ClientPlugin(commands) -> client_api.validate_commands(commands)
            _ -> Ok(Nil)
          }
        }),
      )
      use _ <- result.try(extension.initialise(setup))
      list.try_each(extension.plugins, apply_schema_migration(ledger, _))
    })
    |> result.map_error(fn(error) { "it did not install: " <> error })
  })
}

fn apply_schema_migration(
  ledger: store.Store,
  plugin: Plugin,
) -> Result(Nil, String) {
  case plugin {
    MigrationPlugin(SchemaMigration(name, compatibility, apply)) ->
      store.query(ledger, fn(db) {
        use _ <- result.try(case compatibility {
          migration.Additive -> Ok(Nil)
          migration.Breaking -> migration.record(db, name)
        })
        apply(db)
        |> result.map_error(fn(error) { "migration " <> name <> ": " <> error })
      })
    _ -> Ok(Nil)
  }
}

/// Whether `extension` declares its settings in a way the daemon can serve:
/// at most once, under its own name, each key once, with defaults its own
/// check accepts.
fn settings_declared(extension: Extension) -> Result(Nil, String) {
  let declarations =
    plugin_values([extension], fn(_, plugin) {
      case plugin {
        SettingsPlugin(declaration) -> Ok(declaration)
        _ -> Error(Nil)
      }
    })
  case declarations {
    [] -> Ok(Nil)
    [declaration] -> {
      let keys = list.map(declaration.fields, fn(field) { field.key })
      use <- bool.guard(
        declaration.section != extension.name,
        Error("its settings are declared for " <> declaration.section),
      )
      use <- bool.guard(
        list.length(list.unique(keys)) != list.length(keys),
        Error("it declares a setting twice"),
      )
      settings.sound(declaration)
      |> result.map_error(fn(reason) {
        "its settings' defaults are refused: " <> reason
      })
    }
    _ -> Error("it declares its settings more than once")
  }
}

/// Each installed extension's declared settings section, in registry order.
/// The daemon lists its own sections before these.
pub fn settings_sections(
  installed: List(Extension),
) -> List(declared_settings.Declared) {
  list.filter_map(installed, fn(extension) {
    list.find_map(extension.plugins, fn(plugin) {
      case plugin {
        SettingsPlugin(declaration) ->
          Ok(declared_settings.Declared(extension.description, declaration))
        _ -> Error(Nil)
      }
    })
  })
}

/// Extensions whose requirements are all installed, and the ones missing
/// one. Quarantine cascades: what an absent extension was needed for cannot
/// run either.
fn satisfied(
  installed: List(Extension),
) -> #(List(Extension), List(Quarantined)) {
  let names = list.map(installed, fn(extension) { extension.name })
  let unmet = fn(extension: Extension) {
    list.filter(extension.requires, fn(name) { !list.contains(names, name) })
  }
  case list.partition(installed, fn(extension) { unmet(extension) == [] }) {
    #(kept, []) -> #(kept, [])
    #(kept, missing) -> {
      let #(kept, cascaded) = satisfied(kept)
      let rejected =
        list.map(missing, fn(extension) {
          quarantined(
            extension,
            "it requires "
              <> string.join(unmet(extension), ", ")
              <> ", which is not installed",
          )
        })
      #(kept, list.append(rejected, cascaded))
    }
  }
}

/// Extensions the default selection can run, and the ones it cannot: a
/// default-enabled extension whose requirement is not enabled with it, or
/// one that conflicts with another already enabled by default.
fn agreeable(
  installed: List(Extension),
  default_enabled: List(String),
) -> #(List(Extension), List(Quarantined)) {
  let enabled = fn(name) { list.contains(default_enabled, name) }
  sift(installed, fn(kept, extension) {
    use <- bool.guard(!enabled(extension.name), Ok(Nil))
    use _ <- result.try(
      case list.find(extension.requires, fn(name) { !enabled(name) }) {
        Ok(missing) ->
          Error("the default selection does not enable " <> missing)
        Error(_) -> Ok(Nil)
      },
    )
    let selection =
      list.filter([extension, ..kept], fn(other: Extension) {
        enabled(other.name)
      })
    case conflict(selection) {
      Some(reason) -> Error("the default selection cannot have " <> reason)
      None -> Ok(Nil)
    }
  })
}

/// Why these extensions cannot all be enabled at once, if they cannot.
pub fn conflict(selected: List(Extension)) -> Option(String) {
  let strategies =
    plugin_values(selected, fn(_, plugin) {
      case plugin {
        CompactionPlugin(strategy) -> Ok(strategy)
        _ -> Error(Nil)
      }
    })
  let contributions =
    list.flat_map(selected, fn(extension) {
      list.map(declared(extension), Prepared(extension.name, _))
    })
  case
    module_clash(contributions),
    duplicate_capabilities(list.map(contributions, fn(item) { item.value })),
    list.length(strategies) > 1
  {
    Some(reason), _, _ -> Some(reason)
    None, True, _ -> Some("duplicate capabilities")
    None, _, True -> Some("multiple compaction strategies")
    None, _, _ -> None
  }
}

const approved_choice_renames = [#("lcm", "coding-lcm")]

const approved_transcript_seq_lookups = ["lcm-memory"]

/// Installed extensions' data upgrades, in registry/plugin order, not session
/// selection order. Each migration owns its markers and transaction boundaries.
pub fn migrate(
  installed: List(Extension),
  ledger: store.Store,
  home: String,
  origins: worktree.Origins,
  backup: String,
) -> Result(List(#(String, Int)), String) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      MigrationPlugin(DataMigration(name, compatibility, run)) ->
        Ok(
          #(name, compatibility, fn() {
            run_data_migration(extension, ledger, home, backup, origins, run)
          }),
        )
      _ -> Error(Nil)
    }
  })
  |> list.try_map(fn(declared) {
    let #(name, compatibility, run) = declared
    migration.apply(ledger, name, compatibility, run)
    |> result.map(fn(count) { #(name, count) })
  })
}

fn run_data_migration(
  extension: Extension,
  ledger: store.Store,
  home: String,
  backup: String,
  origins: worktree.Origins,
  run: fn(DataMigrationContext) -> Result(Int, String),
) -> Result(Int, String) {
  run(DataMigrationContext(
    storage_of(extension, ledger),
    home,
    backup,
    origins,
    approved_choice_renamer(extension.name, ledger),
    approved_transcript_seq_lookup(extension.name, ledger),
  ))
}

fn approved_choice_renamer(
  extension_name: String,
  ledger: store.Store,
) -> fn() -> Result(Int, String) {
  case
    list.find(approved_choice_renames, fn(entry) { entry.1 == extension_name })
  {
    Ok(#(former, current)) -> fn() {
      rename_session_choices(storage.host(ledger), former, current)
    }
    Error(Nil) -> fn() {
      Error(extension_name <> " has no approved session choice rename")
    }
  }
}

fn approved_transcript_seq_lookup(
  extension_name: String,
  ledger: store.Store,
) -> fn(sqlight.Connection, String, Int) -> Result(Option(Int), String) {
  case list.contains(approved_transcript_seq_lookups, extension_name) {
    True -> {
      let transcript = storage.core(storage.host(ledger)).transcript
      fn(db, session, seq) {
        use found <- result.map(transcript.seqs(db, session, seq - 1, 1))
        list.first(found) |> option.from_result
      }
    }
    False -> fn(_db, _session, _seq) {
      Error(extension_name <> " has no approved transcript sequence lookup")
    }
  }
}

/// The name of every migration `installed` declares, schema and data: each
/// breaking one a home may record that this build knows.
pub fn migration_names(installed: List(Extension)) -> List(String) {
  extension_values(installed, fn(_, plugin) {
    case plugin {
      MigrationPlugin(declared) -> Ok(declared.name)
      _ -> Error(Nil)
    }
  })
}

/// The name of every breaking migration `installed` declares.
pub fn breaking_migration_names(installed: List(Extension)) -> List(String) {
  extension_values(installed, fn(_, plugin) {
    case plugin {
      MigrationPlugin(declared)
        if declared.compatibility == migration.Breaking
      -> Ok(declared.name)
      _ -> Error(Nil)
    }
  })
}

/// Every installed owner's transfer declarations, regardless of selection.
/// Each adapter's `bindings`, `disarm`, `occurrences`, `refuse`, and `activate` receive
/// the store scoped to the adapter's extension.
pub fn transfers(installed: List(Extension)) -> List(transfer.Adapter) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      TransferPlugin(adapter) ->
        Ok(
          transfer.Adapter(
            ..adapter,
            bindings: fn(context: transfer.BindingsContext) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.transfers",
              ))
              let scope = storage_of(extension, storage.ledger(context.storage))
              adapter.bindings(gate_bindings(
                transfer.BindingsContext(..context, storage: scope),
                extension,
              ))
            },
            disarm: fn(unscoped, binding) {
              use _ <- result.try(storage.require_host(
                unscoped,
                "extension.transfers",
              ))
              adapter.disarm(rescope(extension, unscoped), binding)
            },
            occurrences: fn(unscoped, sessions, since) {
              use _ <- result.try(storage.require_host(
                unscoped,
                "extension.transfers",
              ))
              adapter.occurrences(rescope(extension, unscoped), sessions, since)
            },
            refuse: fn(unscoped, arrival) {
              use _ <- result.try(storage.require_host(
                unscoped,
                "extension.transfers",
              ))
              adapter.refuse(rescope(extension, unscoped), arrival)
            },
            activate: fn(context: transfer.Activation, connection) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.transfers",
              ))
              let storage = rescope(extension, context.storage)
              adapter.activate(
                gate_activation(
                  transfer.Activation(..context, storage:),
                  extension,
                ),
                connection,
              )
            },
          ),
        )
      _ -> Error(Nil)
    }
  })
}

/// `extension`'s handle on the store `unscoped` carries.
fn rescope(extension: Extension, unscoped: storage.Storage) -> storage.Storage {
  storage_of(extension, storage.ledger(unscoped))
}

/// The installed extension named `name`, if there is one.
pub fn named(
  installed: List(Extension),
  name: String,
) -> Result(Extension, Nil) {
  list.find(installed, fn(extension) { extension.name == name })
}

/// Every plugin payload `pick` accepts across these extensions, in registry
/// order, with the owning extension's name.
fn plugin_values(
  installed: List(Extension),
  pick: fn(String, Plugin) -> Result(a, Nil),
) -> List(a) {
  installed
  |> list.flat_map(fn(extension) {
    extension.plugins
    |> list.filter_map(fn(plugin) { pick(extension.name, plugin) })
  })
}

/// `plugin_values` with the owning extension itself, for callbacks the host
/// scopes to it.
fn extension_values(
  installed: List(Extension),
  pick: fn(Extension, Plugin) -> Result(a, Nil),
) -> List(a) {
  installed
  |> list.flat_map(fn(extension) {
    extension.plugins
    |> list.filter_map(fn(plugin) { pick(extension, plugin) })
  })
}

/// A managed contribution with nothing in it, for record updates.
pub fn empty() -> Managed {
  Managed(
    "",
    "",
    [],
    [],
    [],
    [],
    [],
    [],
    fn(_, _) { Nil },
    None,
    None,
    fn() { Nil },
    fn() { Ok(Nil) },
    None,
  )
}

/// Every Python module contributed by `value`, both exclusive and shared.
pub fn all_python_modules(value: Managed) -> List(String) {
  list.append(value.python_modules, value.shared_python_modules)
}

/// A static hook that receives every inner call.
pub fn hook_plugin(
  ask: fn(hook.Context, hook.Event) -> hook.Verdict,
) -> Plugin {
  HookPlugin(ask, fn() { None })
}

/// A static plugin's contribution, known without loading or preparing it.
pub fn declare(plugin: Plugin) -> Option(Managed) {
  case plugin {
    ToolPlugin(contribution) ->
      Some(
        Managed(
          ..empty(),
          instructions: contribution.instructions,
          tools: contribution.tools,
          python_modules: contribution.python_modules,
          shared_python_modules: contribution.shared_python_modules,
          routes: contribution.routes,
        ),
      )
    CommandPlugin(commands) -> Some(Managed(..empty(), commands: commands))
    HookPlugin(ask, calls) ->
      Some(Managed(..empty(), hook: Some(ask), inner_hook_calls: calls()))
    _ -> None
  }
}

/// Host composition helper: collect static tool and command contributions.
/// Managed preparation callbacks are not called.
pub fn declared(extension: Extension) -> List(Managed) {
  extension.plugins |> list.map(declare) |> option.values
}

/// The aggregate command routes are included so capability validation sees
/// them: a plugin route cannot squat the "commands" namespace.
pub fn contribution_routes(
  routes: List(Route),
  commands: List(command.Command(command.Context)),
) -> List(Route) {
  list.append(routes, command_routes(commands))
}

/// Aggregate `commands.*` kernel routes over one materialized command list.
/// Commands reach state through the calling session's own context.
fn command_routes(
  commands: List(command.Command(command.Context)),
) -> List(Route) {
  [
    #("commands", fn(context: host.Context, method, args) {
      command.respond(commands, context.session_state, method, args)
    }),
  ]
}

/// Python modules are compared by `module_clash`, which names the extensions.
pub fn duplicate_capabilities(values: List(Managed)) -> Bool {
  let tools =
    values
    |> list.flat_map(fn(value) { value.tools })
    |> list.map(fn(tool) { tool.definition.name })
  let commands =
    values
    |> list.flat_map(fn(value) { value.commands })
    |> list.map(fn(command) { command.name })
  // The aggregate command routes take the "commands" namespace.
  let namespaces = [
    "commands",
    ..list.flat_map(values, fn(value) {
      list.map(value.routes, fn(route) { route.0 })
    })
  ]
  conflicts.duplicate_capabilities(tools, namespaces, commands)
}

/// Host composition helper: return the first compaction strategy in the supplied
/// extension order, or `None`. Pass the applicable enabled selection.
pub fn compaction(installed: List(Extension)) -> Option(compaction.Strategy) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      CompactionPlugin(value) ->
        Ok(
          compaction.Strategy(
            ..value,
            project: fn(context: compaction.Context, history) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.compaction",
              ))
              value.project(scope_compaction(context, extension), history)
            },
            compact: fn(context: compaction.Context, history) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.compaction",
              ))
              value.compact(scope_compaction(context, extension), history)
            },
            horizon: fn(host: storage.Storage, session) {
              use _ <- result.try(storage.require_host(
                host,
                "extension.compaction",
              ))
              value.horizon(
                session_storage_of(extension, storage.ledger(host), session),
                session,
              )
            },
          ),
        )
      _ -> Error(Nil)
    }
  })
  |> list.first
  |> option.from_result
}

/// Every installed extension's session cleanup, in registry order.
pub fn cleaners(installed: List(Extension)) -> List(Cleaner) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      CleanPlugin(clean) -> Ok(clean)
      _ -> Error(Nil)
    }
  })
}

/// Every installed extension's quota source with its extension's name, in
/// registry order.
pub fn quota_sources(
  installed: List(Extension),
) -> List(#(String, usage_feed.Source)) {
  plugin_values(installed, fn(name, plugin) {
    case plugin {
      QuotaPlugin(source) -> Ok(#(name, source))
      _ -> Error(Nil)
    }
  })
}

/// The profile model rules of the installed extension named `extension`.
pub fn profile_model(
  installed: List(Extension),
  extension: String,
) -> Option(ProfileModel) {
  plugin_values(installed, fn(name, plugin) {
    case plugin {
      ProfileModelPlugin(rules) if name == extension -> Ok(rules)
      _ -> Error(Nil)
    }
  })
  |> list.first
  |> option.from_result
}

/// The agent launch of the extension named `extension`, when it is among
/// `extensions` and runs its profiles through an agent.
pub fn agent_launch(
  extensions: List(Extension),
  extension: String,
) -> Option(fn(profiles.Provider) -> Result(AgentLaunch, String)) {
  plugin_payload(extensions, extension, fn(plugin) {
    case plugin {
      AgentPlugin(launch) -> Ok(launch)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

pub type AgentRoute {
  LocalAgent(AgentLaunch)
  RemoteAgent(ProxiedAgent)
}

pub fn agent_route(
  selected: List(Extension),
  profile: profiles.Provider,
  model: String,
) -> Result(Option(AgentRoute), String) {
  case agent_launch(selected, profile.extension) {
    Some(launch) ->
      launch(profile) |> result.map(fn(agent) { Some(LocalAgent(agent)) })
    None ->
      proxied_agent(selected, profile.extension, model)
      |> option.map(fn(agent) {
        result.map(agent, fn(agent) { Some(RemoteAgent(agent)) })
      })
      |> option.unwrap(Ok(None))
  }
}

pub fn proxied_agent(
  extensions: List(Extension),
  extension: String,
  model: String,
) -> Option(Result(ProxiedAgent, String)) {
  use agent <- option.then(
    plugin_payload(extensions, extension, fn(plugin) {
      case plugin {
        AgentProxyPlugin(agent) -> Ok(agent)
        _ -> Error(Nil)
      }
    })
    |> option.from_result,
  )
  agent(model)
}

/// Every installed extension's key environment lookup, in registry order,
/// composed into the value key account readers are given.
pub fn key_environment(installed: List(Extension)) -> KeyEnvironment {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      KeyEnvironmentPlugin(names) -> Ok(names)
      _ -> Error(Nil)
    }
  })
  |> key_environment.new
}

/// The history and workspace followers of `installed`, in its order. The
/// runtime passes every declared extension, quarantined ones included.
pub fn followers(installed: List(Extension)) -> List(follow.Follower) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      FollowPlugin(value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

/// The due-schedule readers of `installed`, in its order. The runtime passes
/// every declared extension, quarantined ones included.
pub fn schedules(
  installed: List(Extension),
) -> List(fn(store.Store, Int) -> Result(List(Due), String)) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      SchedulePlugin(due) ->
        Ok(fn(ledger, now) { due(storage_of(extension, ledger), now) })
      _ -> Error(Nil)
    }
  })
}

/// The stats readers of `installed`, in its order, each with its
/// extension's name.
pub fn stats(
  installed: List(Extension),
) -> List(
  #(String, fn(store.Store, StatsWindow) -> Result(List(StatsFact), String)),
) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      StatsPlugin(facts) ->
        Ok(
          #(extension.name, fn(ledger, window) {
            facts(storage_of(extension, ledger), window)
          }),
        )
      _ -> Error(Nil)
    }
  })
}

/// The tool namers of `installed`, in its order, each with its extension's
/// name.
pub fn tool_names(
  installed: List(Extension),
) -> List(
  #(
    String,
    fn(store.Store, List(String)) -> Result(List(#(String, String)), String),
  ),
) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      ToolNamesPlugin(names) ->
        Ok(
          #(extension.name, fn(ledger, recorded) {
            names(storage_of(extension, ledger), recorded)
          }),
        )
      _ -> Error(Nil)
    }
  })
}

/// Every enabled notes layer, in registry order.
pub fn notes(installed: List(Extension)) -> List(compaction.Notes) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      NotesPlugin(value) ->
        Ok(
          compaction.Notes(
            ..value,
            read: fn(context: compaction.Context, history) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.notes",
              ))
              let context = scope_compaction(context, extension)
              value.read(context, history)
            },
            compact: fn(context: compaction.Context, history, prepared) {
              use _ <- result.try(storage.require_host(
                context.storage,
                "extension.notes",
              ))
              let context = scope_compaction(context, extension)
              value.compact(context, history, prepared)
            },
          ),
        )
      _ -> Error(Nil)
    }
  })
}

/// `context` with `storage` scoped to the extension whose strategy or notes
/// layer it is given to, bound to the context's session.
fn scope_compaction(
  context: compaction.Context,
  extension: Extension,
) -> compaction.Context {
  compaction.Context(
    ..context,
    storage: session_storage_of(
      extension,
      storage.ledger(context.storage),
      context.session,
    ),
  )
}

/// Every enabled fold provider, in registry order.
pub fn folds(installed: List(Extension)) -> List(compaction.Folds) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      FoldPlugin(compaction.ScopedFolds(name, owners, apply)) ->
        Ok(
          compaction.Folds(name, owners, fn(ledger, session, project, history) {
            apply(
              session_storage_of(extension, ledger, session),
              session,
              project,
              history,
            )
          }),
        )
      _ -> Error(Nil)
    }
  })
}

/// The enabled models catalogs with their extensions' names, in registry order.
fn catalogs(installed: List(Extension)) -> List(#(String, ModelCatalog)) {
  plugin_values(installed, fn(name, plugin) {
    case plugin {
      ModelsPlugin(catalog) -> Ok(#(name, routed_catalog(name, catalog)))
      _ -> Error(Nil)
    }
  })
}

fn routed_catalog(name: String, catalog: ModelCatalog) -> ModelCatalog {
  ModelCatalog(
    ..catalog,
    reload: option.map(catalog.reload, fn(reload) {
      fn() { network_context.routed(network.Extension(name), reload) }
    }),
  )
}

/// How long every catalog together may take to reload.
const reload_timeout_ms = 60_000

/// Refetch every saved profile's model list and every file a catalog keeps,
/// all at once. `profiles` are the saved profiles' extensions and endpoints.
/// The outcomes come back once per catalog in registry order, named by its
/// extension; one still fetching at the deadline is reported as such.
pub fn reload_catalogs(
  installed: List(Extension),
  profiles: List(#(String, Option(String))),
  keys: KeyEnvironment,
) -> List(#(String, Result(Nil, String))) {
  let files =
    catalogs(installed)
    |> list.filter_map(fn(entry) {
      use reload <- result.map(option.to_result({ entry.1 }.reload, Nil))
      #(entry.0, reload)
    })
  // Profiles sharing a list refetch it once.
  let lists = remote_reloads(installed, profiles, keys)
  let reloads =
    list.index_map(list.append(files, lists), fn(item, i) { #(i, item) })
  let answers = process.new_subject()
  list.each(reloads, fn(entry) {
    let #(i, #(_, reload)) = entry
    process.spawn_unlinked(fn() {
      process.send(answers, #(i, result.flatten(albedo_protect.attempt(reload))))
    })
  })
  let expired = process.new_subject()
  let timer = albedo_clock.send_after(expired, reload_timeout_ms, Nil)
  let received =
    process.new_selector()
    |> process.select_map(answers, Some)
    |> process.select_map(expired, fn(_) { None })
    |> gather(list.length(reloads), dict.new())
  process.cancel_timer(timer)
  let late =
    "still fetching after " <> int.to_string(reload_timeout_ms / 1000) <> "s"
  catalogs(installed)
  |> list.filter_map(fn(entry) {
    let outcomes =
      list.filter_map(reloads, fn(reload) {
        let #(i, #(owner, _)) = reload
        use <- bool.guard(owner != entry.0, Error(Nil))
        Ok(dict.get(received, i) |> result.unwrap(Error(late)))
      })
    case outcomes, result.partition(outcomes) {
      [], _ -> Error(Nil)
      _, #(_, []) -> Ok(#(entry.0, Ok(Nil)))
      _, #(_, failed) ->
        Ok(#(entry.0, Error(string.join(list.reverse(failed), "; "))))
    }
  })
}

fn remote_reloads(
  installed: List(Extension),
  profiles: List(#(String, Option(String))),
  keys: KeyEnvironment,
) -> List(#(String, fn() -> Result(Nil, String))) {
  list.filter_map(profiles, fn(profile) {
    remote_listing(installed, profile.0, profile.1, keys)
  })
  |> list.map(fn(remote) { #(#(remote.0, remote.1), remote.2) })
  |> dict.from_list
  |> dict.to_list
  |> list.map(fn(entry) {
    let #(#(owner, key), fetch) = entry
    #(owner, fn() {
      model_lists.refetch(owner, key, fetch) |> result.replace(Nil)
    })
  })
}

fn gather(
  selector: process.Selector(Option(#(Int, a))),
  left: Int,
  received: Dict(Int, a),
) -> Dict(Int, a) {
  case left {
    0 -> received
    _ ->
      case process.selector_receive_forever(selector) {
        Some(#(i, outcome)) ->
          gather(selector, left - 1, dict.insert(received, i, outcome))
        None -> received
      }
  }
}

/// What the catalogs say of `model` as the extension named `provider` serves
/// it: that extension's catalog first, then the other enabled ones in order,
/// with matching `context`, `reasoning`, and `modalities` model facts applied
/// even when no catalog answers. Asking the provider first gives a profile
/// without a base url its own provider's facts for an id an earlier catalog
/// also lists, such as Antigravity's Claude models.
pub fn model_info(
  installed: List(Extension),
  provider: String,
  model: String,
  endpoint: Option(String),
) -> Option(ModelInfo) {
  let #(own, others) =
    list.partition(catalogs(installed), fn(entry) { entry.0 == provider })
  let catalog =
    list.find_map(list.append(own, others), fn(entry) {
      { entry.1 }.lookup(model, endpoint) |> option.to_result(Nil)
    })
    |> option.from_result
  with_model_facts(catalog, provider, model, endpoint)
}

/// Apply matching `context`, `reasoning`, and `modalities` entries from
/// `model-facts.json` to `catalog`, preferring the serving route over a
/// fallback catalog identity. Returns `None` when `catalog` is `None` and no
/// model fact matches.
pub fn with_model_facts(
  catalog: Option(ModelInfo),
  provider: String,
  model: String,
  endpoint: Option(String),
) -> Option(ModelInfo) {
  let info =
    option.unwrap(catalog, ModelInfo(..blank_model(model, provider), endpoint:))
  let route = #(provider, option.or(endpoint, info.endpoint), model)
  let target = #(info.provider, option.or(info.endpoint, endpoint), info.model)
  let context =
    context_limits.lookup(context_limits.table().entries, route, target)
  let reasoning =
    reasoning_facts.lookup(reasoning_facts.table().entries, route, target)
  let modalities =
    modality_facts.lookup(modality_facts.table().entries, route, target)
  let matched =
    list.any(
      [
        option.is_some(catalog),
        option.is_some(context),
        option.is_some(reasoning),
        option.is_some(modalities),
      ],
      fn(present) { present },
    )
  use <- bool.guard(!matched, None)
  info
  |> apply_fact(context, fn(info, entry: context_limits.Entry) {
    with_context_limit(
      info,
      entry.context_tokens,
      "context-limits (" <> entry.id <> ")",
    )
  })
  |> apply_fact(reasoning, fn(info, entry: reasoning_facts.Entry) {
    with_reasoning(
      info,
      entry.efforts,
      entry.default_effort,
      "reasoning (" <> entry.id <> ")",
    )
  })
  |> apply_fact(modalities, fn(info, entry: modality_facts.Entry) {
    with_input_modalities(info, entry.input, "modalities (" <> entry.id <> ")")
  })
  |> Some
}

fn apply_fact(
  info: ModelInfo,
  matched: Option(entry),
  update: fn(ModelInfo, entry) -> ModelInfo,
) -> ModelInfo {
  option.map(matched, update(info, _)) |> option.unwrap(info)
}

/// an empty listing falls through to the next catalog.
fn model_names(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
  read: fn(String, Listing) -> List(String),
) -> List(String) {
  catalogs(installed)
  |> list.fold_until([], fn(_, entry) {
    case read(entry.0, { entry.1 }.list(provider, endpoint, keys)) {
      [] -> list.Continue([])
      names -> list.Stop(names)
    }
  })
}

/// The ids `listing` shows a picker, for the catalog named `owner`. A remote
/// list can wait on its first fetch, see `provider_model_names_ready`.
pub fn listed(owner: String, listing: Listing) -> List(String) {
  case listing {
    Unlisted -> []
    Local(ids) -> ids
    Remote(key, fetch, fallback) ->
      model_lists.ids(owner, key, network_context.carried(fetch), fallback)
    Shown(listing, _) -> listed(owner, listing)
  }
}

/// `listed`, with a `Shown` list narrowed to its picker's choices
/// and the ids in `keep`.
fn chosen(owner: String, listing: Listing, keep: List(String)) -> List(String) {
  case listing {
    Shown(listing, choices) -> choices(listed(owner, listing), keep)
    _ -> listed(owner, listing)
  }
}

/// The remote list behind a provider and endpoint, with the catalog owning it.
fn remote_listing(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> Result(#(String, String, fn() -> Result(List(String), String)), Nil) {
  case network.resolve(network.Extension(provider)) {
    Error(reason) -> Ok(#(provider, "network-route", fn() { Error(reason) }))
    Ok(route) -> {
      use <- network_context.with_route(route)
      use catalog_provider <- result.try(catalog_provider(installed, provider))
      find_remote_listing(installed, catalog_provider, endpoint, keys)
    }
  }
}

fn find_remote_listing(
  installed: List(Extension),
  catalog_provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> Result(#(String, String, fn() -> Result(List(String), String)), Nil) {
  catalogs(installed)
  |> list.find_map(fn(entry) {
    remote({ entry.1 }.list(catalog_provider, endpoint, keys))
    |> result.map(fn(found) {
      #(entry.0, found.0, network_context.carried(found.1))
    })
  })
}

fn remote(
  listing: Listing,
) -> Result(#(String, fn() -> Result(List(String), String)), Nil) {
  case listing {
    Remote(key, fetch, _) -> Ok(#(key, fetch))
    Shown(listing, _) -> remote(listing)
    Unlisted | Local(_) -> Error(Nil)
  }
}

/// The first plugin payload `pick` accepts in the extension named `name`.
fn plugin_payload(
  installed: List(Extension),
  name: String,
  pick: fn(Plugin) -> Result(a, Nil),
) -> Result(a, Nil) {
  named(installed, name)
  |> result.try(fn(extension) { list.find_map(extension.plugins, pick) })
}

/// The model ids an extension's profiles can use at `endpoint`, from the
/// catalogs that list its declared models.dev namespace.
pub fn provider_model_names(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> List(String) {
  provider_names(installed, provider, endpoint, keys, listed)
}

pub fn provider_model_choices(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
  keep: List(String),
) -> List(String) {
  provider_names(installed, provider, endpoint, keys, fn(owner, listing) {
    chosen(owner, listing, keep)
  })
}

fn provider_names(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
  read: fn(String, Listing) -> List(String),
) -> List(String) {
  network_context.routed(network.Extension(provider), fn() {
    catalog_provider(installed, provider)
    |> result.map(model_names(installed, _, endpoint, keys, read))
    |> result.replace_error("no catalog for this provider")
  })
  |> result.unwrap([])
}

/// Whether `provider_model_names` answers without waiting on a first fetch:
/// the first catalog that lists the provider's namespace has its ids at hand.
pub fn provider_model_names_ready(
  installed: List(Extension),
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> Bool {
  case
    network.resolve(network.Extension(provider)),
    catalog_provider(installed, provider)
  {
    Error(_), _ | _, Error(Nil) -> True
    Ok(route), Ok(catalog_provider) -> {
      use <- network_context.with_route(route)
      catalog_names_ready(installed, catalog_provider, endpoint, keys)
    }
  }
}

fn catalog_names_ready(
  installed: List(Extension),
  catalog_provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> Bool {
  catalogs(installed)
  |> list.find_map(fn(entry) {
    listing_ready(entry.0, { entry.1 }.list(catalog_provider, endpoint, keys))
  })
  |> result.unwrap(True)
}

fn listing_ready(owner: String, listing: Listing) -> Result(Bool, Nil) {
  case listing {
    Unlisted | Local([]) -> Error(Nil)
    Local(_) -> Ok(True)
    Remote(key, _, _) -> Ok(model_lists.ready(owner, key))
    Shown(listing, _) -> listing_ready(owner, listing)
  }
}

/// The catalog namespace the extension named `provider` declares.
fn catalog_provider(
  installed: List(Extension),
  provider: String,
) -> Result(String, Nil) {
  named(installed, provider)
  |> result.try(model_provider)
  |> result.map(fn(value) { value.catalog_provider })
}

/// What `extension` does with the profiles that name it.
fn model_provider(extension: Extension) -> Result(ModelProvider, Nil) {
  list.find_map(extension.plugins, fn(plugin) {
    case plugin {
      ModelProviderPlugin(provider) -> Ok(provider)
      _ -> Error(Nil)
    }
  })
}

/// Normalizes an endpoint url: empty or whitespace becomes `None`.
pub fn clean_endpoint(endpoint: String) -> Option(String) {
  case string.trim(endpoint) {
    "" -> None
    url -> Some(url)
  }
}

/// The service an enabled extension mounts, if any. Its handler receives
/// the `Daemon` with `storage` scoped to that extension.
pub fn service(
  selected: List(Extension),
  name: String,
) -> Result(Service, Nil) {
  use extension <- result.try(named(selected, name))
  use service <- result.map(
    list.find_map(extension.plugins, fn(plugin) {
      case plugin {
        ServicePlugin(service) -> Ok(service)
        _ -> Error(Nil)
      }
    }),
  )
  Service(..service, handle: fn(daemon: Daemon, path, read, live) {
    case storage.require_host(daemon.storage, "extension.service") {
      Error(reason) ->
        response.new(403)
        |> response.set_header("content-type", "text/plain; charset=utf-8")
        |> response.set_body(mist.Bytes(bytes_tree.from_string(reason)))
      Ok(Nil) -> {
        let scope = storage_of(extension, storage.ledger(daemon.storage))
        let daemon = gate_daemon(Daemon(..daemon, storage: scope), extension)
        service.handle(daemon, path, read, live)
      }
    }
  })
}

/// Every web search the extensions answer, in registry order.
/// Each provider's `search` receives its query with `storage` scoped to the
/// extension that answers it.
pub fn searches(
  installed: List(Extension),
  ledger: store.Store,
) -> List(web_search.Provider) {
  search_providers(installed, fn(extension, provider, query) {
    run_search(extension, provider, ledger, query.session, query)
  })
}

/// Every web search the extensions answer for `session`, in registry order.
/// Each provider's `search` rejects queries for another session and binds its
/// `storage` handle to `session`.
pub fn session_searches(
  installed: List(Extension),
  ledger: store.Store,
  session: String,
) -> List(web_search.Provider) {
  search_providers(installed, fn(extension, provider, query) {
    case query.session == session {
      False -> Error("search query session mismatch")
      True -> run_search(extension, provider, ledger, session, query)
    }
  })
}

fn search_providers(
  installed: List(Extension),
  run: fn(Extension, web_search.Provider, web_search.Query) ->
    Result(web_search.Answer, String),
) -> List(web_search.Provider) {
  extension_values(installed, fn(extension, plugin) {
    case plugin {
      SearchPlugin(provider) ->
        Ok(
          web_search.Provider(..provider, search: fn(query: web_search.Query) {
            run(extension, provider, query)
          }),
        )
      _ -> Error(Nil)
    }
  })
}

fn run_search(
  extension: Extension,
  provider: web_search.Provider,
  ledger: store.Store,
  session: String,
  query: web_search.Query,
) -> Result(web_search.Answer, String) {
  let scope = session_storage_of(extension, ledger, session)
  use <- network_context.routed(network.Extension(extension.name))
  provider.search(web_search.Query(..query, storage: scope))
}

/// The saved profiles that can score lines or embed texts, by name, asked for
/// `session`. `keys` is the runtime's key environment. A profile whose
/// extension is not among `installed` is left out.
pub fn finders(
  installed: List(Extension),
  ledger: store.Store,
  session: String,
  keys: KeyEnvironment,
) -> retrieval.Finders {
  let saved =
    profiles.providers(settings.home())
    |> result.unwrap([])
    |> list.filter_map(fn(profile) {
      use extension <- result.try(named(installed, profile.extension))
      use provider <- result.map(model_provider(extension))
      #(extension, provider, profile_context(profile, session, keys, ledger))
    })
  retrieval.Finders(
    attenders: list.filter_map(saved, fn(entry) {
      let #(extension, provider, context) = entry
      use attend <- result.map(option.to_result(provider.attend, Nil))
      use question <- retrieval.Attender(context.profile)
      routed_model(context, extension, attend(_, question))
    }),
    embedders: list.filter_map(saved, fn(entry) {
      let #(extension, provider, context) = entry
      use embed <- result.map(option.to_result(provider.embed, Nil))
      use model, texts <- retrieval.Embedder(context.profile)
      ModelContext(..context, model:)
      |> routed_model(extension, embed(_, texts))
    }),
  )
}

/// Whether `profile` can run a session: its extension can, and it was not saved
/// as one that only embeds text or scores lines.
pub fn chats(installed: List(Extension), profile: profiles.Provider) -> Bool {
  profile.chat && runs_sessions(installed, profile.extension)
}

/// Whether the extension named `provider` can run a session. One that is not
/// installed counts, so its profiles still say it is missing.
pub fn runs_sessions(installed: List(Extension), provider: String) -> Bool {
  named(installed, provider)
  |> result.try(model_provider)
  |> result.map(fn(value) { option.is_some(value.resolve) })
  |> result.unwrap(True)
}

fn profile_context(
  profile: profiles.Provider,
  session: String,
  keys: KeyEnvironment,
  ledger: store.Store,
) -> ModelContext {
  ModelContext(
    home: settings.home(),
    session:,
    profile: profile.name,
    provider: profile.extension,
    model: profile.model,
    protocol: profile.protocol,
    effort: option.then(profile.effort, fn(level) {
      types.parse_effort(level) |> option.from_result
    }),
    tier: None,
    fast: False,
    cyber_access: None,
    keys:,
    storage: unscoped(ledger),
  )
}

fn routed_model(
  context: ModelContext,
  extension: Extension,
  run: fn(ModelContext) -> Result(a, String),
) -> Result(a, String) {
  use route <- result.try(model_route(context))
  use <- network_context.with_route(route)
  run(scope_model(context, extension))
}

/// Collect worktree providers in the supplied extension order.
/// The caller supplies the applicable enabled selection.
pub fn worktree_providers(
  installed: List(Extension),
) -> List(worktree.Provider) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      WorktreePlugin(provider) -> Ok(provider)
      _ -> Error(Nil)
    }
  })
}

/// Image-generation drivers from the applicable active selection, in registry order.
pub fn imagegens(installed: List(Extension)) -> List(imagegen.Provider) {
  plugin_values(installed, fn(name, plugin) {
    case plugin {
      ImagegenPlugin(provider) -> {
        let generate = provider.generate
        Ok(
          imagegen.Provider(..provider, generate: fn(request) {
            use <- network_context.routed(network.Extension(name))
            generate(request)
          }),
        )
      }
      _ -> Error(Nil)
    }
  })
}

/// Collect static sign-in declarations in the supplied extension order.
/// Dynamic login resolvers are handled separately by `resolve_login`.
pub fn logins(installed: List(Extension)) -> List(oauth.Login) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      LoginPlugin(login) -> Ok(login)
      _ -> Error(Nil)
    }
  })
}

/// The sign-in a resolver names for `provider`, when no static one does,
/// with how that resolver keeps its credential.
pub fn resolve_login(
  installed: List(Extension),
  home: String,
  provider: String,
) -> Option(Result(#(oauth.Resolved, oauth.Keep), String)) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      LoginResolverPlugin(resolve, keep) -> Ok(#(resolve, keep))
      _ -> Error(Nil)
    }
  })
  |> list.find_map(fn(resolver) {
    let #(resolve, keep) = resolver
    resolve(home, provider)
    |> option.map(
      result.map(_, fn(login) {
        #(login, fn(creds, credential) { keep(creds, provider, credential) })
      }),
    )
    |> option.to_result(Nil)
  })
  |> option.from_result
}

/// The first installed reader owns the retained plan even when the session
/// disables that extension. Without a reader a replacement plan is empty.
pub fn acp_plan(
  installed: List(Extension),
  ledger: store.Store,
  session: String,
) -> Result(List(json.Json), String) {
  let readers =
    extension_values(installed, fn(owner, plugin) {
      case plugin {
        AcpPlanPlugin(read) -> Ok(#(owner, read))
        _ -> Error(Nil)
      }
    })
  case readers {
    [] -> Ok([])
    [#(owner, read), ..] ->
      read(session_storage_of(owner, ledger, session), session)
  }
}

/// The first installed `McpServersPlugin`, in registry order. Disabled
/// extensions still answer, because the settings they check are global.
pub fn mcp_servers(installed: List(Extension)) -> Option(McpServers) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      McpServersPlugin(servers) -> Ok(servers)
      _ -> Error(Nil)
    }
  })
  |> list.first
  |> option.from_result
}

/// Where an editor HTTP MCP server's stored sign-in stands: none until the
/// user signs in, then signed in, or needed again for `reason`. `issuer` is
/// the authorization server it signs in at. A server albedo does not sign in
/// to here, such as one over plain http on another machine, has no sign-in
/// for `reason`.
pub type EditorSignIn {
  EditorNoSignIn
  EditorNeedsSignIn(reason: String, issuer: Option(String))
  EditorSignedIn(issuer: Option(String))
  EditorSignInUnavailable(reason: String)
}

/// The sign-ins of an ACP editor's HTTP servers, each by the session's
/// workspace and the server's URL: `status(workspace, url)`, `start(target)`,
/// and `sign_out(workspace, url)`, True when there was a sign-in.
pub type EditorSignIns {
  EditorSignIns(
    status: fn(String, String) -> EditorSignIn,
    start: fn(editor_mcp.SignInTarget) -> Result(EditorStart, String),
    sign_out: fn(String, String) -> Result(Bool, String),
  )
}

/// A checked editor sign-in: its `provider`, named without the network, and
/// `resolve`, which discovers its login and how its credential is kept.
pub type EditorStart {
  EditorStart(
    provider: String,
    resolve: fn() -> Result(#(oauth.Resolved, oauth.Keep), String),
  )
}

/// The first installed editor MCP sign-ins, in registry order, whether or
/// not its extension is enabled.
pub fn editor_sign_ins(installed: List(Extension)) -> Option(EditorSignIns) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      EditorMcpPlugin(sign_ins:, ..) -> Ok(sign_ins)
      _ -> Error(Nil)
    }
  })
  |> list.first
  |> option.from_result
}

/// The first installed editor MCP probe, in registry order, whether or not
/// its extension is enabled.
pub fn editor_mcp_probe(
  installed: List(Extension),
) -> Option(
  fn(List(editor_mcp.McpServer), String) ->
    Result(editor_mcp.Catalogues, String),
) {
  plugin_values(installed, fn(_, plugin) {
    case plugin {
      EditorMcpPlugin(probe:, ..) -> Ok(probe)
      _ -> Error(Nil)
    }
  })
  |> list.first
  |> option.from_result
}

/// Ask the matching provider extension about Fast mode for this context.
/// A provider without a callback reports unavailable; an absent matching
/// provider reports unknown. The provider callback may resolve credentials.
pub fn fast_mode(
  installed: List(Extension),
  context: ModelContext,
) -> FastMode {
  with_provider_route(context, "extension.fast_mode", FastUnknown, fn() {
    check_fast_mode(installed, context)
  })
}

fn with_provider_route(
  context: ModelContext,
  call: String,
  unknown: fn(String) -> a,
  run: fn() -> a,
) -> a {
  case storage.require_host(context.storage, call) {
    Error(reason) -> unknown(reason)
    Ok(Nil) ->
      case model_route(context) {
        Error(reason) -> unknown(reason)
        Ok(route) -> network_context.with_route(route, run)
      }
  }
}

fn check_fast_mode(
  installed: List(Extension),
  context: ModelContext,
) -> FastMode {
  installed
  |> list.find_map(fn(extension) {
    use <- bool.guard(
      when: extension.name != context.provider,
      return: Error(Nil),
    )
    extension_fast_mode(extension, context)
  })
  |> result.unwrap(FastUnknown(
    "no enabled model provider extension handles this profile",
  ))
}

fn extension_fast_mode(
  extension: Extension,
  context: ModelContext,
) -> Result(FastMode, Nil) {
  use provider <- result.map(model_provider(extension))
  case provider.fast_mode {
    Some(check) -> check(scope_model(context, extension))
    None -> FastUnavailable("provider extension does not implement fast mode")
  }
}

/// an unknown tier list does not mean the model has no tiers
pub fn tiers(installed: List(Extension), context: ModelContext) -> Tiers {
  with_provider_route(context, "extension.tiers", TiersUnknown, fn() {
    check_tiers(installed, context)
  })
}

fn check_tiers(installed: List(Extension), context: ModelContext) -> Tiers {
  installed
  |> list.find_map(fn(extension) {
    use <- bool.guard(
      when: extension.name != context.provider,
      return: Error(Nil),
    )
    extension_tiers(extension, context)
  })
  |> result.unwrap(TiersUnknown(
    "no enabled model provider extension handles this profile",
  ))
}

fn extension_tiers(
  extension: Extension,
  context: ModelContext,
) -> Result(Tiers, Nil) {
  use provider <- result.map(model_provider(extension))
  case provider.tiers {
    Some(check) -> check(scope_model(context, extension))
    None -> TiersUnavailable("provider extension does not implement tiers")
  }
}

/// Ask the matching provider's catalogue callback for per-model access facts.
/// Return an error when no enabled provider implements the callback.
/// An absent per-model fact means unverified, not unsupported.
pub fn cyber_catalog(
  installed: List(Extension),
  context: ModelContext,
) -> Result(List(#(String, Option(Bool))), String) {
  use _ <- result.try(storage.require_host(
    context.storage,
    "extension.cyber_catalog",
  ))
  use route <- result.try(model_route(context))
  use <- network_context.with_route(route)
  installed
  |> list.find_map(fn(item) {
    case item.name == context.provider {
      False -> Error(Nil)
      True ->
        item.plugins
        |> list.find_map(fn(plugin) {
          case plugin {
            CyberCatalogPlugin(check) -> Ok(check(scope_model(context, item)))
            _ -> Error(Nil)
          }
        })
    }
  })
  |> result.unwrap(Error(
    "no enabled model provider extension verifies Daybreak Blue",
  ))
}

/// Verify access through the matching provider callback. An absent callback
/// returns `Ok(False)`; a callback verification error propagates.
pub fn cyber_access(
  installed: List(Extension),
  context: ModelContext,
) -> Result(Bool, String) {
  use _ <- result.try(storage.require_host(
    context.storage,
    "extension.cyber_access",
  ))
  installed
  |> list.find_map(fn(item) {
    case item.name == context.provider {
      False -> Error(Nil)
      True ->
        item.plugins
        |> list.find_map(fn(plugin) {
          case plugin {
            CyberAccessPlugin(check) -> Ok(#(item, check))
            _ -> Error(Nil)
          }
        })
    }
  })
  |> result.map(fn(callback) {
    use route <- result.try(model_route(context))
    use <- network_context.with_route(route)
    callback.1(scope_model(context, callback.0))
  })
  |> result.unwrap(Ok(False))
}

/// Fetch, at most once per endpoint, the list a catalog derives its per-model
/// facts from: the api a gateway serves a model on, the price tier its window
/// starts under. A session that never lists models would otherwise resolve
/// against facts no fetch has written and take the catalog's name-based
/// fallback for an answer. Waits on the shared fetch only while nothing is
/// saved, as a listing's first fetch does, and keeps the catalog's fallback
/// when the fetch fails.
fn prime_catalog(
  installed: List(Extension),
  context: ModelContext,
  endpoint: Option(String),
) -> Nil {
  case
    list.filter(catalogs(installed), fn(entry) { entry.0 == context.provider })
  {
    [#(owner, catalog), ..] -> {
      let _primed =
        listed(owner, catalog.list(context.provider, endpoint, context.keys))
      Nil
    }
    [] -> Nil
  }
}

/// Resolve an upstream through providers in the supplied extension order.
/// The first `Some` result wins, including an error. Return an error if no
/// provider handles the context. Resolution may perform credential I/O.
pub fn upstream(
  installed: List(Extension),
  context: ModelContext,
  endpoint: Option(String),
) -> Result(Upstream, String) {
  use _ <- result.try(storage.require_host(
    context.storage,
    "extension.upstream",
  ))
  // A profile that cannot be read is left for its provider to refuse.
  let chatting =
    profiles.named(context.home, context.profile)
    |> result.map(chats(installed, _))
    |> result.unwrap(True)
  use <- bool.guard(
    !chatting,
    Error(context.profile <> " cannot chat; choose another profile in /model"),
  )
  use route <- result.try(model_route(context))
  use <- network_context.with_route(route)
  prime_catalog(installed, context, endpoint)
  list.filter_map(installed, fn(extension) {
    use provider <- result.try(model_provider(extension))
    use resolve <- result.map(option.to_result(provider.resolve, Nil))
    fn(context) { resolve(scope_model(context, extension)) }
  })
  |> list.fold_until(
    Error("no enabled model provider extension handles this profile"),
    fn(_, resolve) {
      case resolve(context) {
        None ->
          list.Continue(Error(
            "no enabled model provider extension handles this profile",
          ))
        Some(answer) -> list.Stop(answer)
      }
    },
  )
  |> result.map(fn(upstream) { route_upstream(upstream, route) })
}

fn route_upstream(upstream: Upstream, route: route.Route) -> Upstream {
  let stream = upstream.stream
  Upstream(
    ..upstream,
    stream: fn(request, on_event) {
      network_context.with_route(route, fn() { stream(request, on_event) })
    },
    count: option.map(upstream.count, fn(count) {
      fn(request) { network_context.with_route(route, fn() { count(request) }) }
    }),
    files: option.map(upstream.files, fn(files) {
      Files(
        upload: fn(name, mime, bytes) {
          network_context.with_route(route, fn() {
            files.upload(name, mime, bytes)
          })
        },
        delete: fn(id) {
          network_context.with_route(route, fn() { files.delete(id) })
        },
      )
    }),
  )
}

/// Host only. Bind a model to a provider once. Count and stream must see
/// the same readable input, but only streaming fills the output limit.
pub fn bind_model(
  upstream: Upstream,
  info: Option(ModelInfo),
  effort: Option(types.Effort),
  limits: types.ImageLimits,
  ceiling: fn() -> OutputCeiling,
  copies: fn(List(types.Input)) -> List(types.Input),
) -> Upstream {
  let #(output, stream) = case upstream.output {
    NoCeiling -> {
      let bound = Upstream(..upstream, output: ceiling())
      #(bound.output, fn(request, on_event) {
        upstream.stream(as_sent(bound, request), on_event)
      })
    }
    specified -> #(specified, upstream.stream)
  }
  let prepare = fn(input) { list.map(input, types.readable_input(limits, _)) }
  let readable = fn(request: types.Request, input) {
    types.Request(
      ..request,
      input: types.within_request_budget(copies(input), limits),
    )
  }
  Upstream(
    ..upstream,
    model_info: info,
    resolved_effort: effort,
    images: limits,
    output:,
    stream: fn(request, on_event) {
      stream(readable(request, prepare(request.input)), on_event)
    },
    count: option.map(upstream.count, fn(count) {
      fn(request: types.Request) {
        let input = prepare(request.input)
        // Counting would send the clips a second time.
        use <- bool.guard(
          list.any(input, types.carries_clip),
          Error(types.Unsupported("a request with clips is not counted")),
        )
        count(readable(request, input))
      }
    }),
  )
}

/// The base url the session's profile saves, when it names one: the host a
/// catalog's list must be fetched from, not the provider's default.
fn model_route(context: ModelContext) -> Result(route.Route, String) {
  network.resolve_model(context.profile, network.Extension(context.provider))
}

/// `context` with `storage` scoped to the provider extension it is given
/// to, bound to the context's session.
fn scope_model(context: ModelContext, extension: Extension) -> ModelContext {
  ModelContext(
    ..context,
    storage: session_storage_of(
      extension,
      storage.ledger(context.storage),
      context.session,
    ),
  )
}

/// Why these contributions cannot load together: a Python module declared by
/// two contributions without every contributor placing it in
/// `shared_python_modules`, or a module mixed between exclusive and shared.
pub fn module_clash(contributions: List(Prepared)) -> Option(String) {
  list.map(contributions, fn(item) {
    #(
      item.extension,
      item.value.python_modules,
      item.value.shared_python_modules,
    )
  })
  |> conflicts.module_clash
}

/// Deduplicate `modules` by canonical module name while preserving the first
/// occurrence's spelling.
pub fn unique_python_modules(modules: List(String)) -> List(String) {
  conflicts.unique_python_modules(modules)
}

/// The public kind used in extension summaries and skill requirements.
pub fn plugin_kind(plugin: Plugin) -> String {
  case plugin {
    ContextPlugin(_) -> "context"
    ToolPlugin(_) -> "tool"
    PythonPreloadPlugin(_) -> "python_preload"
    OwnedManagedPlugin(_) | ManagedPlugin(_) -> "managed"
    CommandPlugin(_) -> "commands"
    HookPlugin(..) -> "hook"
    ExternalAnswerPlugin(_) -> "external_answer"
    CompactionPlugin(_) -> "compaction"
    NotesPlugin(_) -> "notes"
    FoldPlugin(_) -> "folds"
    ModelsPlugin(_) -> "models"
    ModelProviderPlugin(_) -> "model_provider"
    CyberAccessPlugin(_) -> "cyber_access"
    CyberCatalogPlugin(_) -> "cyber_access"
    LoginPlugin(_) -> "login"
    LoginResolverPlugin(..) -> "login"
    ServicePlugin(_) -> "service"
    StartupPlugin(_) -> "startup"
    GlancePlugin(..) -> "glance"
    ClientPlugin(_) -> "client"
    MigrationPlugin(_) -> "migration"
    CleanPlugin(_) -> "clean"
    SearchPlugin(_) -> "search"
    WorktreePlugin(_) -> "worktree"
    ImagegenPlugin(_) -> "imagegen"
    SettingsPlugin(_) -> "settings"
    TransferPlugin(_) -> "transfer"
    QuotaPlugin(_) -> "quota"
    ProfileModelPlugin(_) -> "profile_model"
    AgentPlugin(_) -> "agent"
    AgentProxyPlugin(_) -> "agent_proxy"
    KeyEnvironmentPlugin(_) -> "key_environment"
    FollowPlugin(_) -> "follow"
    SchedulePlugin(_) -> "schedule"
    StatsPlugin(_) -> "stats"
    ToolNamesPlugin(_) -> "tool_names"
    McpServersPlugin(_) -> "mcp_servers"
    EditorMcpPlugin(..) -> "editor_mcp"
    AcpPlanPlugin(_) -> "acp_plan"
    FeaturePlugin(_) -> "feature"
    LinkedSummaryPlugin(_) -> "linked_summary"
    PlatformPlugin(_) -> "platform"
  }
}

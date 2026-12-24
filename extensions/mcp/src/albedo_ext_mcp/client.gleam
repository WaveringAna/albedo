//// One MCP server connection: a process that owns its transport, numbers
//// albedo's requests, matches their responses, and answers what the server
//// asks. Over stdio the process owns the server's port, and over a unix
//// socket the socket it connected to, both speaking newline-delimited
//// frames; over streamable HTTP each message goes out as its own POST from a
//// linked worker (`mcp/http`), which reads the JSON or SSE response and
//// hands the messages back.
////
//// Opening follows the 2026-07-28 revision's backward-compatibility rules
//// (basic/versioning, basic/transports/stdio and streamable-http): a
//// `server/discover` probe first, the `initialize` handshake for a server
//// that does not answer it as a 2026-07-28 server would.

import albedo_clock
import albedo_ext_mcp/channels_wire
import albedo_ext_mcp/client_notices.{type Notices}
import albedo_ext_mcp/client_posts.{type Posts}
import albedo_ext_mcp/client_progress.{type Reporting, Reporting}
import albedo_ext_mcp/client_protocol.{
  type Channel, type Era, type Frames, Closed, Exited, Frames, Legacy, Line,
  Modern, Other,
} as protocol
import albedo_ext_mcp/client_subscriptions.{
  type ResourceNotice, type Step, type Subscriptions,
}
import albedo_ext_mcp/held_requests
import albedo_ext_mcp/http
import albedo_ext_mcp/jsonrpc.{type Incoming, type Rejection}
import albedo_ext_mcp/open_failure
import albedo_http/buffered
import albedo_http/route
import albedo_ports
import albedo_ports/subprocess
import albedo_ports/unix_socket
import albedo_process
import albedo_process/actor_call
import albedo_sdk/mcp_check.{type Kind}
import albedo_sdk/network
import albedo_sdk/network_context
import gleam/bool
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// How long a stdio server may leave the `server/discover` probe unanswered
/// before `initialize` follows it. The probe stays open, so a slow 2026-07-28
/// server that answers it later is still recognised.
const probe_ms = 1000

/// Pages a list may take before the server's cursor is not believed.
const max_pages = 100

/// The Events extension's identifier (extension negotiation, 2026-07-28
/// basic/versioning). A server advertising it under `capabilities.extensions`
/// may be sent `events/*`; a client declares it per request to say it
/// understands them.
pub const events_extension = protocol.events_extension

pub const skills_extension = protocol.skills_extension

const owner_exited = Failed("the MCP client owner exited", mcp_check.Unreachable)

/// Bearer tokens a client remembers having attached: a refresh replaces the
/// last one, so a few cover a long-lived client.
const max_attached = 4

/// How long closing an HTTP session waits for its DELETE.
const delete_ms = 1500

/// Reconnections in a row that may hear nothing before the server's stream
/// is given up, and the longest wait between them.
const max_listen_failures = 8

const max_listen_wait_ms = 60_000

/// How long a `subscriptions/listen` request waits for its acknowledgement,
/// which a server sends before anything else on it. Once acknowledged, it
/// stays open until either side ends it.
const acknowledge_ms = 10_000

pub type Transport {
  /// A server run as `executable arguments` with exactly `environment`.
  Stdio(executable: String, arguments: List(String), environment: Environment)
  /// A server this process reaches at the unix socket `path` and owns: the
  /// same newline-delimited frames as a stdio server's port, with no program
  /// behind it.
  Socket(path: String)
  /// A streamable HTTP endpoint, the headers every request carries, and
  /// its OAuth sign-in when it may have one.
  Http(url: String, headers: List(#(String, String)), auth: Option(Auth))
}

/// An HTTP server's OAuth sign-in (MCP basic/authorization). `token(None)`
/// is the bearer token for the next request, None when the server has no
/// sign-in; `token(Some(refused))` replaces a token the server refused with
/// 401, refreshing it once. Error means the server needs the user to sign
/// in, and why. `challenged(status, www_authenticate)` records a 401 or 403
/// the token could not get past and returns that reason.
pub type Auth {
  Auth(
    token: fn(Option(String)) -> Result(Option(String), String),
    challenged: fn(Int, String) -> String,
  )
}

/// Why a client did not start.
pub type StartError {
  /// The connection did not open, for `reason`, a failure of `kind`.
  Failed(reason: String, kind: Kind)
  /// The server wants an OAuth sign-in albedo does not have.
  NeedsSignIn(reason: String)
}

/// An Erlang port environment: names to values, or to `false` to unset.
pub type Environment =
  subprocess.PortEnvironment

/// The albedo session a client works for, which every message it sends names
/// in `_meta` so a session-aware server can tell sessions apart.
pub type Identity =
  protocol.Identity

/// Constructs a session `Identity` for a client.
pub fn identity(id: String, name: String) -> Identity {
  protocol.Identity(id:, name:)
}

pub type Failure {
  /// No answer within the request's timeout; the request was cancelled and
  /// its outcome is unknown.
  Timeout
  /// The server answered with a JSON-RPC error.
  Rejected(code: Int, message: String)
  /// The connection failed or closed before the answer came.
  Lost(reason: String)
  /// The answer did not have the shape the method promises.
  Invalid(reason: String)
  /// The server refused the request for want of a sign-in, or of a wider
  /// one, before running it.
  Unauthorized(reason: String)
}

/// What a held request reports to its listener (see `hold`).
pub type Streamed =
  held_requests.Streamed(Failure)

pub opaque type Client {
  /// `opened` is the `server/discover` or `initialize` result; `modern` says
  /// which, because only a 2026-07-28 server negotiates extensions per
  /// request.
  Client(
    subject: Subject(Message),
    pid: Pid,
    opened: Dynamic,
    modern: Bool,
    /// The values the transport sends, as the client was started with them.
    sent: List(String),
  )
}

type Message {
  Call(
    method: String,
    params: String,
    headers: List(#(String, String)),
    extensions: List(String),
    timeout: Int,
    progress: Option(Reporting),
    reply: Subject(Result(Dynamic, Failure)),
  )
  Expired(id: Int)
  /// The gap after request `id`'s last progress report has ended.
  Flush(id: Int)
  /// The caller gave up on the request it asked for with this key.
  CancelCall(key: String)
  Watch(changed: fn() -> Nil)
  /// The server said its event types changed, or which they are.
  WatchEvents(changed: fn() -> Nil)
  /// Hand each channel event the server pushes to `notify`.
  WatchChannel(notify: fn(channels_wire.Event) -> Nil)
  /// Hold a request open, handing its stream to `notify`; replies its id.
  Hold(
    method: String,
    params: String,
    headers: List(#(String, String)),
    extensions: List(String),
    intake: held_requests.Intake,
    notify: fn(Streamed) -> Nil,
    reply: Subject(Int),
  )
  /// The listener of a held request took one notification of `size` bytes.
  Taken(id: Int, size: Int)
  /// Cancel a held request, replying once it is.
  CancelHold(id: Int, reason: String, reply: Subject(Nil))
  /// A held request's HTTP stream ended.
  StreamEnded(id: Int, end: http.StreamEnd)
  Transfer(owner: Pid, reply: Subject(Result(Nil, Nil)))
  OwnerDown
  Close
  FromChannel(Channel)
  /// The session id an HTTP response assigned.
  Session(id: String)
  /// The messages of one frame of `size` bytes that an HTTP worker heard on
  /// the response stream of `request`, or with None on any other stream: the
  /// server's own, or a POST that carried no request.
  Received(request: Option(Int), messages: List(Incoming), size: Int)
  /// A worker finished its POST; `id` is the request it carried, if any.
  Posted(worker: Pid, id: Option(Int), outcome: http.Outcome)
  /// A worker's POST was refused for want of a sign-in.
  Denied(worker: Pid, id: Option(Int), reason: String)
  /// A long-lived HTTP stream could not pass its authorization challenge.
  StreamDenied(reason: String)
  /// The stream `worker` held for the server's own messages ended.
  Listened(worker: Pid, end: http.StreamEnd)
  Relisten
  /// Subscription `id`, the `failures`th attempt in a row, should have been
  /// acknowledged by now.
  Unacknowledged(id: Int, failures: Int)
  /// Watch these resource URIs and tell `notify` what becomes of them.
  WatchResources(uris: List(String), notify: fn(ResourceNotice) -> Nil)
  /// The HTTP stream of resource subscription `id` ended.
  Watched(id: Int, end: http.StreamEnd)
  /// Ask for the watched resources again after their stream dropped.
  Rewatch(generation: Int)
  /// A worker is about to put this bearer token on a request; the reply
  /// says the client has noted it.
  Attach(token: String, reply: Subject(Nil))
}

type Waiter {
  Caller(reply: Subject(Result(Dynamic, Failure)))
  /// `server/discover` or `initialize`, sent while opening.
  Opener
}

type Pending {
  Pending(waiter: Waiter, timer: process.Timer)
}

type Link {
  /// A stdio server's port, which the client owns.
  Pipe(port: Port)
  /// A server's connected unix socket, which the client owns.
  Wire(socket: unix_socket.Socket)
  Web(
    url: String,
    headers: List(#(String, String)),
    auth: Option(Auth),
    session: Option(String),
  )
}

/// Where opening the connection is.
type Opening {
  Opening(
    started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
    /// The `server/discover` probe, while it waits.
    probe: Option(Int),
    /// Whether the probe was sent again after the server refused its version.
    reprobed: Bool,
    handshake: Handshake,
    /// Over HTTP, the result `initialize` returned while
    /// `notifications/initialized` waits to be accepted, so no request can
    /// overtake it.
    announcing: Option(Dynamic),
    /// When the start gives up, in monotonic ms, taken before the transport
    /// opened.
    deadline: Int,
  )
}

/// Where the `initialize` request is.
type Handshake {
  Unsent
  Sent(id: Int)
  /// The server refused it while the stdio probe was still open.
  Declined(failure: StartError)
}

/// The stream an HTTP server sends its own messages on, or the wait before
/// asking any server for its list changes again.
type Listener {
  Silent
  Listening(worker: Pid, failures: Int)
  Waiting(failures: Int)
}

type State {
  State(
    subject: Subject(Message),
    link: Link,
    /// The frame the channel is still delivering.
    frames: Frames,
    startup_ms: Int,
    next_id: Int,
    pending: Dict(Int, Pending),
    /// The pending requests that asked for progress.
    watched: client_progress.Watches,
    opening: Option(Opening),
    era: Option(Era),
    capabilities: Dynamic,
    /// Who hears list changes, event-type changes and channel events.
    notices: Notices,
    listener: Listener,
    /// The last event the server's stream delivered, "" before any.
    last_event: String,
    subscriptions: Subscriptions,
    session: Option(Identity),
    owner_monitors: List(process.Monitor),
    /// The workers of HTTP POSTs still running; they end in `shut` too.
    posts: Posts,
    /// Requests held open.
    held: held_requests.Holds(Failure),
    /// The generation and timer of the latest resource rewatch backoff.
    rewatch_generation: Int,
    rewatch_timer: Option(process.Timer),
    /// What the server was sent that a reason must not repeat, as the caller
    /// gave it, and the last `max_attached` bearer tokens workers attached,
    /// newest first. An older token, already replaced, is not withheld.
    withheld: List(String),
    attached: List(String),
  )
}

/// Connects and opens the connection within `startup_ms`. The client process
/// is not linked to the caller; `close` ends it. The client monitors `owner`
/// before it opens a port or starts an HTTP worker and shuts down, closing
/// its transport and failing pending callers, when `owner` exits for any
/// reason. If `owner` is already dead, nothing is opened.
pub fn start(
  transport: Transport,
  startup_ms: Int,
  owner: Pid,
) -> Result(Client, StartError) {
  start_with_owners(transport, startup_ms, [owner], None, [])
}

/// Cold preparation watches both owners until transfer to an owned connector.
pub fn start_owned(
  transport: Transport,
  startup_ms: Int,
  preparer: Pid,
  runtime: Pid,
  session: Option(Identity),
  withheld: List(String),
) -> Result(Client, StartError) {
  start_with_owners(
    transport,
    startup_ms,
    list.unique([preparer, runtime]),
    session,
    withheld,
  )
}

/// `start` for a client that works for `session`. Every reason the client
/// gives, starting or after, leaves out `withheld`, the values the transport
/// sends, and the bearer tokens the client attached.
pub fn start_for(
  transport: Transport,
  startup_ms: Int,
  owner: Pid,
  session: Option(Identity),
  withheld: List(String),
) -> Result(Client, StartError) {
  start_with_owners(transport, startup_ms, [owner], session, withheld)
}

fn start_with_owners(
  transport: Transport,
  startup_ms: Int,
  owners: List(Pid),
  session: Option(Identity),
  withheld: List(String),
) -> Result(Client, StartError) {
  use route <- result.try(case transport {
    Stdio(..) | Socket(..) -> Ok(route.Direct)
    Http(..) ->
      network.resolve(network.Mcp)
      |> result.map_error(fn(reason) {
        finished(Failed(reason, mcp_check.Unreachable), withheld)
      })
  })
  let started = process.new_subject()
  let deadline = albedo_clock.monotonic_ms() + albedo_clock.delay_ms(startup_ms)
  let pid =
    network_context.spawn_unlinked(fn() {
      use <- network_context.with_route(route)
      run(transport, startup_ms, deadline, started, owners, session, withheld)
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select(started)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(Failed("the MCP client exited", mcp_check.Unreachable))
    })
    |> process.selector_receive(albedo_clock.delay_ms(startup_ms) + 250)
  case outcome {
    Ok(Ok(#(subject, opened, modern))) -> {
      process.demonitor_process(monitor)
      Ok(Client(subject, pid, opened, modern, withheld))
    }
    Ok(Error(failure)) -> {
      stop(pid, monitor, started)
      Error(failure)
    }
    Error(Nil) -> {
      stop(pid, monitor, started)
      Error(Failed(
        "the MCP server did not initialize in time",
        mcp_check.TimedOut,
      ))
    }
  }
}

/// `failure` as its caller shows it: on one bounded line without `withheld`
/// (`open_failure`).
fn finished(failure: StartError, withheld: List(String)) -> StartError {
  case failure {
    Failed(reason, kind) ->
      Failed(open_failure.new(kind, reason, withheld).reason, kind)
    NeedsSignIn(reason) ->
      NeedsSignIn(signing_in(open_failure.line(reason, withheld)))
  }
}

/// `failure` as a caller or listener hears it: on one bounded line without
/// what the client sent (`withheld_by`), never empty.
fn told(state: State, failure: Failure) -> Failure {
  case failure {
    Timeout -> Timeout
    Rejected(code, message) ->
      Rejected(
        code,
        told_text(state, message, "the MCP server refused the request"),
      )
    Lost(reason) ->
      Lost(told_text(state, reason, "the MCP connection was lost"))
    Invalid(reason) ->
      Invalid(told_text(
        state,
        reason,
        "the MCP server answered in a way albedo cannot use",
      ))
    Unauthorized(reason) ->
      Unauthorized(told_text(state, reason, "the MCP server asks for a sign-in"))
  }
}

/// `text` on one bounded line without what the client sent, or `otherwise`
/// when nothing of it is left.
fn told_text(state: State, text: String, otherwise: String) -> String {
  case open_failure.line(text, withheld_by(state)) {
    "" -> otherwise
    line -> line
  }
}

/// A sign-in reason with nothing of the server's left still says one is due.
fn signing_in(reason: String) -> String {
  case reason {
    "" -> "the MCP server asks for a sign-in"
    reason -> reason
  }
}

/// Kills a client that failed to start, and drops a ready message it sent
/// first, so nothing stray stays in the caller's mailbox.
fn stop(
  pid: Pid,
  monitor: process.Monitor,
  started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
) -> Nil {
  albedo_process.unlink_and_kill(pid)
  let _down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  let _stale_started = process.receive(started, 0)
  Nil
}

/// Acknowledged owner change: the client monitors `owner` first, then
/// drops the previous owner. Error when the client is gone or the new
/// owner is already dead. A failed call may have transferred ownership before
/// its reply was lost, so callers must dispose of the client on Error.
pub fn transfer(client: Client, owner: Pid) -> Result(Nil, Nil) {
  actor_call.try_call(client.subject, 5000, fn(reply) { Transfer(owner, reply) })
  |> result.unwrap(Error(Nil))
}

/// The client's process, for monitoring.
pub fn pid(client: Client) -> Pid {
  client.pid
}

/// The values the transport sends, as the client was started with them. Its
/// own failures already leave them out, and every bearer token it attached.
pub fn sent_values(client: Client) -> List(String) {
  client.sent
}

/// The capabilities the server declared in `server/discover` or
/// `initialize`.
pub fn capabilities(client: Client) -> Dynamic {
  protocol.declared(client.opened)
}

/// Whether the server speaks a 2026-07-28 revision. Only such a server
/// negotiates extensions per request, so only it can be asked for them.
pub fn modern(client: Client) -> Bool {
  client.modern
}

/// The settings object a modern server declared for extension `identifier`
/// (2026-07-28 basic/versioning, "Extension Negotiation"), or None when it
/// did not advertise one. Here a server that speaks an older revision
/// advertises no extensions, even with a stray `extensions` field; skills
/// (`skills.offered`) also accept one an `initialize` answer declares, as
/// SEP-2640 has servers of either revision do.
pub fn extension(client: Client, identifier: String) -> Option(Dynamic) {
  use <- bool.guard(when: !client.modern, return: None)
  decode.run(
    client.opened,
    decode.at(["capabilities", "extensions", identifier], decode.dynamic),
  )
  |> option.from_result
}

/// Whether the server declared the Claude Code channel capability
/// (`capabilities.experimental["claude/channel"]`) when it opened. Only its
/// presence matters: the contract leaves its value an empty object. The
/// experimental object is not revision-scoped, so a server opened with the
/// legacy `initialize` handshake declares it too, and `modern` is not asked.
pub fn channel(client: Client) -> Bool {
  protocol.declares_channel(protocol.declared(client.opened))
}

/// Has the client hand `notify` each channel event the server pushes: first
/// those pushed before this registration (oldest first, at most
/// `channel_backlog`), then each later one. Registering again replaces the
/// callback. A server that declared no channel capability has its pushes
/// dropped, and so is a notification with no content to read.
pub fn on_channel(
  client: Client,
  notify: fn(channels_wire.Event) -> Nil,
) -> Nil {
  process.send(client.subject, WatchChannel(notify))
}

/// What the server says about itself when it opens: its `instructions`, else
/// its `serverInfo` description or title, else "". Untrusted and unbounded.
pub fn description(client: Client) -> String {
  protocol.description(client.opened)
}

/// Whether the server declared that clients may subscribe to its resources
/// (`capabilities.resources.subscribe`).
pub fn resource_updates(client: Client) -> Bool {
  decode.run(
    protocol.declared(client.opened),
    decode.at(["resources", "subscribe"], decode.bool),
  )
  == Ok(True)
}

/// Has the client watch `uris` and tell `notify` each update and what
/// becomes of the subscription; asking again replaces both. A 2026-07-28
/// server watches them on a `subscriptions/listen` request of their own,
/// opened again whenever the URIs change; the one it replaces is cancelled
/// once the new one is acknowledged, so no update falls between them. An
/// older server has no such request: the caller sends `resources/subscribe`
/// itself, and the updates it sends reach `notify` all the same.
pub fn watch_resources(
  client: Client,
  uris: List(String),
  notify: fn(ResourceNotice) -> Nil,
) -> Nil {
  process.send(client.subject, WatchResources(uris, notify))
}

/// Has the client call `changed` whenever the server says its tools,
/// resources, or prompts changed.
pub fn on_change(client: Client, changed: fn() -> Nil) -> Nil {
  process.send(client.subject, Watch(changed))
}

/// Calls `changed` for the next event-type list change, then disarms it.
/// Register again before refreshing the list to retain a change during refresh
/// without letting an idle consumer's mailbox grow with every notification.
pub fn on_events_change(client: Client, changed: fn() -> Nil) -> Nil {
  process.send(client.subject, WatchEvents(changed))
}

/// Sends one request with `params` (a JSON object's text) and waits for its
/// result up to `timeout` ms, after which the server is told it is cancelled.
pub fn request(
  client: Client,
  method: String,
  params: String,
  timeout: Int,
) -> Result(Dynamic, Failure) {
  request_with(client, method, params, [], timeout)
}

/// `request`, mirroring `parameters` (header name, value) into HTTP headers
/// for a 2026-07-28 server, as a tool's `x-mcp-header` asks.
pub fn request_with(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  timeout: Int,
) -> Result(Dynamic, Failure) {
  send_call(client, method, params, parameters, [], timeout, None)
}

/// `request_with`, asking the server to report progress under a token of the
/// client's own (2026-07-28 basic/patterns/progress). `timeout` becomes an
/// idle wait: each notification that moves the request forward goes to
/// `reporting.report` and restarts it, and none keeps the request waiting
/// past `reporting.ceiling` in all.
pub fn request_with_progress(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  timeout: Int,
  reporting: Reporting,
) -> Result(Dynamic, Failure) {
  let ceiling = int.max(reporting.ceiling, timeout)
  let reporting = Reporting(..reporting, ceiling:)
  send_call(client, method, params, parameters, [], timeout, Some(reporting))
}

/// Gives up on the pending request asked for with `key`, as a timeout does:
/// its caller hears it was cancelled and the server is told
/// (2026-07-28 basic/patterns/cancellation). Nothing happens when no such
/// request is pending, as when it was answered first.
pub fn cancel_call(client: Client, key: String) -> Nil {
  process.send(client.subject, CancelCall(key))
}

/// `request_with` for a request that declares the client understands
/// extension `identifiers`: each goes in the per-request
/// `clientCapabilities.extensions` object with empty settings, as the
/// extension negotiation asks. A server that speaks an older revision
/// ignores the declaration; the caller decides whether that is usable.
pub fn request_with_extensions(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
) -> Result(Dynamic, Failure) {
  send_call(client, method, params, parameters, extensions, timeout, None)
}

fn send_call(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
  progress: Option(Reporting),
) -> Result(Dynamic, Failure) {
  let longest = option.map(progress, fn(asked) { asked.ceiling })
  let wait = albedo_clock.delay_ms(option.unwrap(longest, timeout)) + 1000
  case
    actor_call.try_call(client.subject, wait, fn(reply) {
      Call(method, params, parameters, extensions, timeout, progress, reply)
    })
  {
    Ok(outcome) -> outcome
    Error(actor_call.TimedOut) -> Error(Timeout)
    Error(actor_call.CalleeDown) -> Error(Lost("the MCP connection closed"))
  }
}

/// Sends one request that stays open, as `events/stream` does, and returns
/// its id. Unlike `request` it has no timeout: `notify` gets each
/// notification tagged with the id, then `Ended` once, from the client's own
/// process, so it should only send a message on. The listener reports each
/// notification it takes with `taken`; one that falls behind `intake` has
/// the request cancelled. `cancel_hold` ends it early.
pub fn hold(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  intake: held_requests.Intake,
  notify: fn(Streamed) -> Nil,
) -> Result(Int, Failure) {
  case
    actor_call.try_call(client.subject, 5000, fn(reply) {
      Hold(method, params, parameters, extensions, intake, notify, reply)
    })
  {
    Ok(id) -> Ok(id)
    Error(actor_call.TimedOut) -> Error(Timeout)
    Error(actor_call.CalleeDown) -> Error(Lost("the MCP connection closed"))
  }
}

/// Tells the client that the listener of held request `id` took one
/// notification of `size` bytes, which makes room for another.
pub fn taken(client: Client, id: Int, size: Int) -> Nil {
  process.send(client.subject, Taken(id, size))
}

/// Cancels a held request: over HTTP by aborting its stream, otherwise with
/// `notifications/cancelled` giving `reason`. Once this returns, everything
/// the listener will hear has been sent to it.
pub fn cancel_hold(client: Client, id: Int, reason: String) -> Nil {
  let _cancelled =
    actor_call.try_call(client.subject, 5000, fn(reply) {
      CancelHold(id, reason, reply)
    })
  Nil
}

/// Every item of a paginated list such as `tools/list`, following
/// `nextCursor`; `key` names the items in each page. Each page has `timeout`.
pub fn list(
  client: Client,
  method: String,
  key: String,
  timeout: Int,
) -> Result(List(Dynamic), Failure) {
  use collected <- result.map(
    fold_pages(client, method, key, timeout, [], fn(collected, items) {
      Continue([items, ..collected])
    }),
  )
  list.flatten(list.reverse(collected))
}

/// What a page fold does after a page.
pub type Fold(acc) {
  Continue(acc)
  Stop(acc)
}

/// `step` over each page of a paginated list such as `tools/list`, in
/// order, following `nextCursor` until the list ends or `step` stops; no
/// page is asked for after that. `key` names the items in each page, and
/// each page has `timeout`.
pub fn fold_pages(
  client: Client,
  method: String,
  key: String,
  timeout: Int,
  initial: acc,
  step: fn(acc, List(Dynamic)) -> Fold(acc),
) -> Result(acc, Failure) {
  pages(client, method, key, [], timeout, None, initial, step, max_pages)
}

/// `fold_pages` for a list an extension defines, such as `skills/list`:
/// each page's request declares the client understands `extensions`, as
/// `request_with_extensions` does.
pub fn fold_extension_pages(
  client: Client,
  method: String,
  key: String,
  extensions: List(String),
  timeout: Int,
  initial: acc,
  step: fn(acc, List(Dynamic)) -> Fold(acc),
) -> Result(acc, Failure) {
  pages(
    client,
    method,
    key,
    extensions,
    timeout,
    None,
    initial,
    step,
    max_pages,
  )
}

fn pages(
  client: Client,
  method: String,
  key: String,
  extensions: List(String),
  timeout: Int,
  cursor: Option(String),
  acc: acc,
  step: fn(acc, List(Dynamic)) -> Fold(acc),
  left: Int,
) -> Result(acc, Failure) {
  let params = protocol.page_params(cursor)
  use page <- result.try(send_call(
    client,
    method,
    params,
    [],
    extensions,
    timeout,
    None,
  ))
  case protocol.decode_page(method, key, page, left, max_pages) {
    protocol.PageInvalid(reason) -> Error(Invalid(reason))
    protocol.PageDone(items) ->
      case step(acc, items) {
        Stop(acc) | Continue(acc) -> Ok(acc)
      }
    protocol.PageMore(items, next) ->
      case step(acc, items) {
        Stop(acc) -> Ok(acc)
        Continue(acc) ->
          pages(
            client,
            method,
            key,
            extensions,
            timeout,
            next,
            acc,
            step,
            left - 1,
          )
      }
  }
}

/// Asks the client to close its transport and end. Callers that need it gone
/// monitor its pid.
pub fn close(client: Client) -> Nil {
  process.send(client.subject, Close)
}

fn run(
  transport: Transport,
  startup_ms: Int,
  deadline: Int,
  started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
  owners: List(Pid),
  session: Option(Identity),
  withheld: List(String),
) -> Nil {
  let owner_monitors = list.map(owners, process.monitor)
  use <- bool.lazy_guard(
    when: !list.all(owners, process.is_alive),
    return: fn() { process.send(started, Error(owner_exited)) },
  )
  let subject = process.new_subject()
  let link = case transport {
    Stdio(executable, arguments, environment) ->
      protocol.open_port(executable, arguments, environment)
      |> result.map(Pipe)
      |> result.map_error(Failed(_, mcp_check.Unstartable))
    Socket(path) ->
      unix_socket.connect(path, protocol.line_bytes, startup_ms)
      |> result.map(Wire)
      |> result.map_error(unconnected)
    Http(url, headers, auth) ->
      Ok(Web(url, headers, option.map(auth, recorded(_, subject)), None))
  }
  case link {
    Error(failure) -> process.send(started, Error(finished(failure, withheld)))
    Ok(link) -> {
      let state =
        State(
          subject:,
          link:,
          frames: Frames(bytes_tree.new(), 0),
          startup_ms:,
          next_id: 0,
          pending: dict.new(),
          watched: client_progress.new(),
          opening: Some(Opening(started, None, False, Unsent, None, deadline)),
          era: None,
          capabilities: dynamic.properties([]),
          notices: client_notices.new(),
          listener: Silent,
          last_event: "",
          subscriptions: client_subscriptions.new(
            max_listen_failures,
            max_listen_wait_ms,
          ),
          session:,
          owner_monitors: owner_monitors,
          posts: client_posts.new(),
          held: held_requests.new(),
          rewatch_generation: 0,
          rewatch_timer: None,
          withheld:,
          attached: [],
        )
      case probe(state, protocol.newest_modern_version) {
        Ok(state) -> loop(state)
        Error(failure) -> shut(state, failure)
      }
    }
  }
}

fn unconnected(error: unix_socket.ConnectError) -> StartError {
  case error {
    unix_socket.TimedOut ->
      Failed(
        "the MCP server did not accept the connection in time",
        mcp_check.TimedOut,
      )
    unix_socket.Failed(reason) -> Failed(reason, mcp_check.Unreachable)
  }
}

/// `auth` noting with the client each bearer token before a request carries
/// it, so whatever the client hears after that, from any worker, is told
/// without it. A client that does not take the note, gone or stuck, gets no
/// token sent: the request ends there. Its own close needs no note.
fn recorded(auth: Auth, client: Subject(Message)) -> Auth {
  Auth(..auth, token: fn(refused) {
    use token <- result.try(auth.token(refused))
    case token, process.subject_owner(client) == Ok(process.self()) {
      Some(token), False ->
        actor_call.try_call(client, 5000, Attach(token, _))
        |> result.replace(Some(token))
        |> result.replace_error("the MCP connection closed")
      _, _ -> Ok(token)
    }
  })
}

/// Every bearer token the client attached, newest first, and the values
/// it was started with; no reason repeats any of them.
fn withheld_by(state: State) -> List(String) {
  list.append(state.attached, state.withheld)
}

/// Sends `server/discover` as `version`. A stdio server that stays silent
/// gets `initialize` after `probe_ms`; over HTTP every server answers, so the
/// probe waits for it.
fn probe(state: State, version: String) -> Result(State, StartError) {
  let wait = case state.link {
    Pipe(_) | Wire(_) -> int.min(probe_ms, state.startup_ms)
    Web(..) -> state.startup_ms
  }
  let id = state.next_id
  use state <- result.map(send_request(
    state,
    Opener,
    "server/discover",
    "{}",
    [],
    [],
    wait,
    None,
    Some(Modern(version)),
  ))
  update_opening(state, fn(opening) { Opening(..opening, probe: Some(id)) })
}

fn update_opening(state: State, change: fn(Opening) -> Opening) -> State {
  State(..state, opening: option.map(state.opening, change))
}

fn loop(state: State) -> Nil {
  let selector =
    list.fold(
      state.owner_monitors,
      process.new_selector() |> process.select(state.subject),
      fn(selector, monitor) {
        process.select_specific_monitor(selector, monitor, fn(_) { OwnerDown })
      },
    )
  let selector = case state.link {
    Pipe(port) ->
      selector
      |> albedo_ports.select(port, fn(event) {
        FromChannel(protocol.classify(event))
      })
      |> process.select_other(fn(_) { FromChannel(Other) })
    Wire(socket) -> {
      // One line a pass: the rest waits in the socket until the loop is back.
      unix_socket.ready(socket)
      unix_socket.select(selector, socket, fn(event) {
        FromChannel(protocol.classify_socket(event))
      })
    }
    Web(..) -> selector
  }
  case process.selector_receive_forever(selector) {
    OwnerDown -> shut(state, owner_exited)
    Denied(worker, id, reason) ->
      case denied(retire_post(state, worker, id), id, reason) {
        Ok(state) -> loop(state)
        Error(Nil) -> shut(state, NeedsSignIn(reason))
      }
    StreamDenied(reason) -> shut(state, NeedsSignIn(reason))
    FromChannel(Line(bytes, complete)) -> go_on(line(state, bytes, complete))
    Received(request, messages, size) ->
      list.filter(messages, client_progress.related(_, request))
      |> received(state, _, size)
      |> go_on
    message ->
      case handle(state, message) {
        Ok(state) -> loop(state)
        Error(failure) -> shut(state, failure)
      }
  }
}

/// Carries on after a frame, or ends the connection with the state the
/// frame's messages before its failure left, so `shut` stops what they
/// started.
fn go_on(outcome: Result(State, #(State, StartError))) -> Nil {
  case outcome {
    Ok(state) -> loop(state)
    Error(#(state, failure)) -> shut(state, failure)
  }
}

fn transfer_owner(
  state: State,
  new_owner: Pid,
  reply: Subject(Result(Nil, Nil)),
) -> Result(State, StartError) {
  // Monitored before the liveness check, so an owner that dies right after
  // is still seen; the previous owner is dropped only once the new one holds.
  let new_monitor = process.monitor(new_owner)
  case process.is_alive(new_owner) {
    False -> {
      process.demonitor_process(new_monitor)
      process.send(reply, Error(Nil))
      Ok(state)
    }
    True -> {
      list.each(state.owner_monitors, process.demonitor_process)
      process.send(reply, Ok(Nil))
      Ok(State(..state, owner_monitors: [new_monitor]))
    }
  }
}

/// Retire each POST by its worker identity, including replies without an id.
fn retire_post(state: State, worker: Pid, id: Option(Int)) -> State {
  State(..state, posts: client_posts.retire(state.posts, worker, id))
}

/// A request refused for want of a sign-in fails as unauthorized; while the
/// connection is opening, the connection cannot open (Error).
fn denied(state: State, id: Option(Int), reason: String) -> Result(State, Nil) {
  case state.opening, id {
    Some(_), _ -> Error(Nil)
    None, Some(id) ->
      case dict.get(state.pending, id) {
        Ok(Pending(Caller(reply), _)) -> {
          process.send(reply, Error(told(state, Unauthorized(reason))))
          Ok(forget(state, id))
        }
        _ -> Ok(state)
      }
    None, None -> Ok(state)
  }
}

/// Handles one message; an Error ends the connection for that reason.
fn handle(state: State, message: Message) -> Result(State, StartError) {
  case message {
    Call(method, params, headers, extensions, timeout, progress, reply) ->
      send_request(
        state,
        Caller(reply),
        method,
        params,
        headers,
        extensions,
        timeout,
        progress,
        state.era,
      )
    Expired(id) -> expire(state, id)
    Hold(method, params, headers, extensions, intake, notify, reply) ->
      hold_request(
        state,
        method,
        params,
        headers,
        extensions,
        intake,
        notify,
        reply,
      )
    Taken(id, size) ->
      Ok(State(..state, held: held_requests.took(state.held, id, size)))
    CancelHold(id, reason, reply) -> {
      let state = cancel_held(state, id, reason)
      process.send(reply, Nil)
      state
    }
    StreamEnded(id, end) -> held_ended(state, id, end)
    CancelCall(key) -> cancel_keyed(state, key)
    Flush(id) -> Ok(flush(state, id))
    Watch(changed) ->
      Ok(
        State(
          ..state,
          notices: client_notices.on_change(state.notices, changed),
        ),
      )
    WatchEvents(changed) -> {
      let notices = client_notices.on_events_change(state.notices, changed)
      Ok(State(..state, notices:))
    }
    WatchChannel(notify) ->
      Ok(
        State(
          ..state,
          notices: client_notices.on_channel(state.notices, notify),
        ),
      )
    Transfer(new_owner, reply) -> transfer_owner(state, new_owner, reply)
    OwnerDown -> Error(lost("the MCP client owner exited"))
    Close -> Error(lost("the MCP connection closed"))
    FromChannel(Exited(status)) ->
      Error(lost("the MCP server exited with status " <> int.to_string(status)))
    FromChannel(Closed) -> Error(lost("the MCP server closed the connection"))
    FromChannel(Other) -> Ok(state)
    Session(id) -> Ok(apply_session(state, id))
    Posted(worker, id, outcome) ->
      posted(retire_post(state, worker, id), id, outcome)
    // `loop` answers these itself: one can end the connection, and a frame
    // ends it with the state its messages left.
    Denied(..) | StreamDenied(_) | FromChannel(Line(..)) | Received(..) ->
      Ok(state)
    Listened(worker, end) -> listened(state, worker, end)
    Relisten -> relisten(state)
    Unacknowledged(id, failures) ->
      client_subscriptions.overdue(state.subscriptions, id, failures)
      |> advance(state, _)
    WatchResources(uris, notify) -> {
      let state = clear_rewatch(state)
      client_subscriptions.watch(state.subscriptions, uris, notify, state.era)
      |> advance(state, _)
    }
    Watched(id, end) ->
      client_subscriptions.streamed(state.subscriptions, id, end)
      |> advance(state, _)
    Rewatch(generation) -> rewatch(state, generation)
    Attach(token, reply) -> {
      let others = list.filter(state.attached, fn(known) { known != token })
      process.send(reply, Nil)
      Ok(State(..state, attached: list.take([token, ..others], max_attached)))
    }
  }
}

/// Asks for the watched resources again, unless a later watch or backoff
/// replaced the timer that sent `generation`.
fn rewatch(state: State, generation: Int) -> Result(State, StartError) {
  use <- bool.guard(generation != state.rewatch_generation, Ok(state))
  advance(
    State(..state, rewatch_timer: None),
    client_subscriptions.rewatch(state.subscriptions),
  )
}

fn apply_session(state: State, id: String) -> State {
  case state.link, state.era, state.opening {
    // Only `initialize` may assign a session, and a 2026-07-28 server
    // has none.
    Web(..) as web, Some(Legacy(_)), _
    | Web(..) as web, None, Some(Opening(handshake: Sent(_), ..))
    -> State(..state, link: Web(..web, session: Some(id)))
    _, _, _ -> state
  }
}

fn relisten(state: State) -> Result(State, StartError) {
  case state.listener {
    Waiting(failures) -> subscribe(State(..state, listener: Silent), failures)
    _ -> Ok(state)
  }
}

/// Holds the subscriptions `moved` leaves and carries out its steps.
fn advance(
  state: State,
  moved: #(Subscriptions, List(Step)),
) -> Result(State, StartError) {
  let #(subscriptions, steps) = moved
  list.try_fold(steps, State(..state, subscriptions:), step)
}

/// Cancels the pending rewatch timer; a timer already fired is ignored for
/// its older generation.
fn clear_rewatch(state: State) -> State {
  let _cancelled = option.map(state.rewatch_timer, process.cancel_timer)
  State(
    ..state,
    rewatch_generation: state.rewatch_generation + 1,
    rewatch_timer: None,
  )
}

fn step(state: State, next: Step) -> Result(State, StartError) {
  case next {
    client_subscriptions.Cancel(id, reason) -> cancel(state, id, reason)
    client_subscriptions.Relist(failures) -> relist(state, failures)
    client_subscriptions.Watch(uris, failures) ->
      open_resources(state, uris, failures)
    client_subscriptions.Rewatch(wait_ms) -> {
      let state = clear_rewatch(state)
      let timer =
        albedo_clock.send_after(
          state.subject,
          wait_ms,
          Rewatch(state.rewatch_generation),
        )
      Ok(State(..state, rewatch_timer: Some(timer)))
    }
    client_subscriptions.Stop(worker) -> {
      stop_worker(worker)
      Ok(state)
    }
  }
}

/// Sends one request framed for `era`: none for `initialize`. With
/// `progress`, its ceiling and where to report, it asks for progress under
/// its own id as the token.
fn send_request(
  state: State,
  waiter: Waiter,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
  progress: Option(Reporting),
  era: Option(Era),
) -> Result(State, StartError) {
  let id = state.next_id
  // Read before the timers start, so one that fires on time finds its wait
  // has run.
  let now = albedo_clock.monotonic_ms()
  let timer = albedo_clock.send_after(state.subject, timeout, Expired(id))
  let watched =
    client_progress.watch(state.watched, id, timeout, progress, now, fn(ms) {
      albedo_clock.send_after(state.subject, ms, Expired(id))
    })
  let state =
    State(
      ..state,
      next_id: id + 1,
      pending: dict.insert(state.pending, id, Pending(waiter, timer)),
      watched:,
    )
  let token = option.map(progress, fn(_) { id })
  let #(params, headers) =
    protocol.framed(
      era,
      method,
      params,
      parameters,
      extensions,
      state.session,
      token,
    )
  let frame = jsonrpc.request(id, method, params)
  let longest = option.map(progress, fn(asked) { asked.ceiling })
  send(state, Some(id), frame, headers, option.unwrap(longest, timeout))
}

/// Sends one frame. Over HTTP a worker posts it; `id` is the request it
/// carries, whose response the worker waits for.
fn send(
  state: State,
  id: Option(Int),
  frame: StringTree,
  headers: List(#(String, String)),
  timeout: Int,
) -> Result(State, StartError) {
  case state.link {
    Pipe(port) ->
      sent(albedo_ports.send(port, protocol.frame_line(frame)), state)
    Wire(socket) ->
      sent(unix_socket.send(socket, protocol.frame_line(frame)), state)
    Web(url, base, auth, session) -> {
      let owner = state.subject
      let headers = protocol.post_headers(base, session, state.era, headers)
      let resumable = case state.era {
        Some(Legacy(_)) -> True
        _ -> False
      }
      let in_session = session != None
      let sink = sink(owner, id)
      let auth_callbacks =
        option.map(auth, fn(auth) { #(auth.token, auth.challenged) })
      let worker =
        spawn_routed(fn() {
          let posted =
            protocol.authorized(auth_callbacks, headers, fn(headers) {
              http.post(
                url,
                headers,
                frame,
                id,
                in_session,
                resumable,
                timeout,
                sink,
              )
            })
          process.send(owner, case posted {
            Ok(outcome) -> Posted(process.self(), id, outcome)
            Error(reason) -> Denied(process.self(), id, reason)
          })
        })
      Ok(State(..state, posts: client_posts.add(state.posts, id, worker)))
    }
  }
}

/// The bearer token a request without a refusal to answer may carry.
fn current_token(auth: Option(Auth)) -> Option(String) {
  option.then(auth, fn(auth) {
    auth.token(None) |> option.from_result |> option.flatten
  })
}

fn sink(owner: Subject(Message), request: Option(Int)) -> http.Sink {
  http.Sink(
    received: fn(messages, size) {
      process.send(owner, Received(request, messages, size))
    },
    session: fn(id) { process.send(owner, Session(id)) },
  )
}

fn notify(
  state: State,
  method: String,
  fields: List(#(String, json.Json)),
) -> Result(State, StartError) {
  let params = protocol.notification_params(fields, state.session)
  send(state, None, jsonrpc.notification(method, params), [], 10_000)
}

fn expire(state: State, id: Int) -> Result(State, StartError) {
  let now = albedo_clock.monotonic_ms()
  case client_progress.still_heard(state.watched, id, now) {
    Some(remaining) -> Ok(wait_again(state, id, remaining))
    None -> expired(state, id)
  }
}

/// Starts request `id`'s wait over for the `remaining` monotonic ms, in place
/// of the wait it had.
fn wait_again(state: State, id: Int, remaining: Int) -> State {
  case dict.get(state.pending, id) {
    Ok(pending) -> {
      process.cancel_timer(pending.timer)
      let timer = send_in(state.subject, remaining, Expired(id))
      let pending = dict.insert(state.pending, id, Pending(..pending, timer:))
      State(..state, pending:)
    }
    Error(Nil) -> state
  }
}

fn expired(state: State, id: Int) -> Result(State, StartError) {
  case dict.get(state.pending, id), state.opening {
    Error(Nil), _ -> Ok(state)
    // A stdio server left the probe unanswered: try `initialize` too.
    Ok(Pending(Opener, _)),
      Some(Opening(probe: Some(probe), handshake: Unsent, ..))
      if probe == id
    -> handshake(state)
    Ok(Pending(Opener, _)),
      Some(Opening(probe: Some(probe), handshake: Declined(failure), ..))
      if probe == id
    -> Error(failure)
    Ok(Pending(Opener, _)), _ ->
      Error(Failed(
        "the MCP server did not initialize in time",
        mcp_check.TimedOut,
      ))
    Ok(Pending(Caller(reply), _)), _ ->
      give_up(state, id, reply, Timeout, "timed out")
  }
}

/// Answers a caller's request with `failure`, stops waiting for it, and
/// tells the server it is cancelled for `reason`.
fn give_up(
  state: State,
  id: Int,
  reply: Subject(Result(Dynamic, Failure)),
  failure: Failure,
  reason: String,
) -> Result(State, StartError) {
  process.send(reply, Error(told(state, failure)))
  cancel(abandon(forget(state, id), id), id, reason)
}

/// Gives up on the pending request its caller asked for with `key`.
fn cancel_keyed(state: State, key: String) -> Result(State, StartError) {
  case client_progress.keyed(state.watched, key) {
    Ok(id) ->
      case dict.get(state.pending, id) {
        Ok(Pending(Caller(reply), _)) ->
          give_up(state, id, reply, Lost("the call was cancelled"), "cancelled")
        _ -> Ok(state)
      }
    Error(Nil) -> Ok(state)
  }
}

/// Tells the server that this client cancelled request `id`.
fn cancel(state: State, id: Int, reason: String) -> Result(State, StartError) {
  case state.era, state.link {
    // Closing its stream was the cancellation (2026-07-28
    // streamable-http, "Cancellation").
    Some(Modern(_)), Web(..) -> Ok(state)
    _, _ ->
      notify(state, "notifications/cancelled", [
        #("requestId", json.int(id)),
        #("reason", json.string(reason)),
      ])
  }
}

/// Drops a request that has its answer and stops its timer. Its HTTP worker
/// ends by itself once it has read the answer.
fn forget(state: State, id: Int) -> State {
  case dict.get(state.pending, id) {
    Ok(Pending(_, timer)) -> {
      process.cancel_timer(timer)
      Nil
    }
    Error(Nil) -> Nil
  }
  State(
    ..state,
    pending: dict.delete(state.pending, id),
    watched: client_progress.forget(state.watched, id),
  )
}

/// Stops the HTTP worker still waiting on a request that timed out.
fn abandon(state: State, id: Int) -> State {
  State(..state, posts: client_posts.abandon(state.posts, id))
}

/// Sends a request that stays open until its result or a cancel. Over HTTP a
/// worker holds its stream with no deadline, as it holds the server's own.
fn hold_request(
  state: State,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  intake: held_requests.Intake,
  notify: fn(Streamed) -> Nil,
  reply: Subject(Int),
) -> Result(State, StartError) {
  let id = state.next_id
  process.send(reply, id)
  let #(params, headers) =
    protocol.framed(
      state.era,
      method,
      params,
      parameters,
      extensions,
      state.session,
      None,
    )
  let frame = jsonrpc.request(id, method, params)
  let state = State(..state, next_id: id + 1)
  let how = http.Subscribe(frame, id)
  let worker =
    stream(state, how, headers, intake.notice_bytes, StreamEnded(id, _))
  let held = held_requests.add(state.held, id, notify, worker, intake)
  let state = State(..state, held:)
  case worker {
    Some(_) -> Ok(state)
    None -> send(state, Some(id), frame, [], 0)
  }
}

/// Forgets a held request without telling its listener: over HTTP by ending
/// its stream's worker, otherwise by telling the server.
fn cancel_held(
  state: State,
  id: Int,
  reason: String,
) -> Result(State, StartError) {
  let #(held, released) = held_requests.release(state.held, id)
  let state = State(..state, held:)
  case released {
    held_requests.Streaming(worker) -> {
      held_requests.end_worker(worker)
      Ok(state)
    }
    held_requests.Channelled -> cancel(state, id, reason)
    held_requests.Unheld -> Ok(state)
  }
}

/// A held request's HTTP stream ended. A result it carried has already
/// reached the listener, so one still held ended without one. A 404 for the
/// session ends the connection, as it does for any other request.
fn held_ended(
  state: State,
  id: Int,
  end: http.StreamEnd,
) -> Result(State, StartError) {
  case end {
    http.StreamSessionGone -> Error(lost("the MCP server ended the session"))
    _ -> {
      let outcome = Error(told(state, Lost(held_requests.ended_reason(end))))
      Ok(State(..state, held: held_requests.finish(state.held, id, outcome)))
    }
  }
}

/// Hands a notification to the held request it is tagged with. One that
/// overruns its listener cancels that request.
fn tagged(
  state: State,
  method: String,
  params: Dynamic,
  size: Int,
) -> Result(State, StartError) {
  let lost = fn(reason) { told(state, Lost(reason)) }
  let params =
    protocol.held_params(method, params, told_text(
      state,
      _,
      "the MCP server ended the stream",
    ))
  case held_requests.deliver(state.held, method, params, size, lost) {
    Ok(held) -> Ok(State(..state, held:))
    Error(#(id, reason)) -> cancel_held(state, id, reason)
  }
}

/// Adds one channel message's bytes to the frame arriving, and decodes the
/// frame once its newline ends it.
fn line(
  state: State,
  bytes: BitArray,
  complete: Bool,
) -> Result(State, #(State, StartError)) {
  case protocol.append_line(state.frames, bytes, complete) {
    Error(reason) -> Error(#(state, Failed(reason, mcp_check.Malformed)))
    Ok(protocol.Partial(frames)) -> Ok(State(..state, frames:))
    Ok(protocol.Complete(frames, messages, size)) ->
      received(State(..state, frames:), messages, size)
  }
}

/// Handles the messages of one frame of `size` bytes, stopping at the first
/// failure with the state the messages before it left.
fn received(
  state: State,
  messages: List(Incoming),
  size: Int,
) -> Result(State, #(State, StartError)) {
  list.try_fold(messages, state, fn(state, message) {
    receive(state, message, size)
    |> result.map_error(fn(failure) { #(state, failure) })
  })
}

fn receive(
  state: State,
  message: Incoming,
  size: Int,
) -> Result(State, StartError) {
  let subscriptions = state.subscriptions
  use <- bool.guard(
    !held_requests.tagged(state.held, message)
      && client_subscriptions.foreign(subscriptions, state.era, message),
    Ok(state),
  )
  case message {
    jsonrpc.Response(id, outcome) -> receive_response(state, id, outcome)
    jsonrpc.Request(id, "ping") ->
      send(
        state,
        None,
        jsonrpc.result(id, protocol.result_meta(state.session)),
        [],
        10_000,
      )
    jsonrpc.Request(id, method) ->
      send(
        state,
        None,
        jsonrpc.error(
          id,
          jsonrpc.method_not_found,
          "Method not found: " <> method,
        ),
        [],
        10_000,
      )
    jsonrpc.Notification("notifications/subscriptions/acknowledged", params) ->
      advance(state, client_subscriptions.acknowledged(subscriptions, params))
    jsonrpc.Notification("notifications/cancelled", params) ->
      advance(state, client_subscriptions.cancelled(subscriptions, params))
    jsonrpc.Notification("notifications/resources/updated", params) -> {
      client_subscriptions.updated(subscriptions, params)
      Ok(state)
    }
    jsonrpc.Notification("notifications/progress", params) ->
      Ok(progressed(state, params))
    jsonrpc.Notification(method, params) -> heard(state, method, params, size)
  }
}

/// Hands a notification to the listener registered for its method, else to
/// the held request it is tagged with.
fn heard(
  state: State,
  method: String,
  params: Dynamic,
  size: Int,
) -> Result(State, StartError) {
  let capabilities = state.capabilities
  case client_notices.heard(state.notices, capabilities, method, params) {
    Ok(notices) -> Ok(State(..state, notices:))
    Error(Nil) -> tagged(state, method, params, size)
  }
}

/// Accepts a progress notification for the request it names, and asks for
/// a `Flush` once the report gap ends when it held the update.
fn progressed(state: State, params: Dynamic) -> State {
  let now = albedo_clock.monotonic_ms()
  let #(watched, flush) = client_progress.progressed(state.watched, params, now)
  case flush {
    Some(#(id, after)) -> {
      send_in(state.subject, after, Flush(id))
      Nil
    }
    None -> Nil
  }
  State(..state, watched:)
}

/// Reports the update request `id` holds, if it still runs.
fn flush(state: State, id: Int) -> State {
  let now = albedo_clock.monotonic_ms()
  State(..state, watched: client_progress.flush(state.watched, id, now))
}

/// Sends `message` once `remaining` monotonic milliseconds have passed, at
/// whatever scale `albedo_clock` runs timers.
fn send_in(
  subject: Subject(Message),
  remaining: Int,
  message: Message,
) -> process.Timer {
  albedo_clock.send_after(subject, remaining * albedo_clock.scale(), message)
}

fn receive_response(
  state: State,
  id: Int,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, StartError) {
  case dict.get(state.pending, id) {
    Error(Nil) -> {
      let held = held_requests.finish(state.held, id, completed(state, outcome))
      client_subscriptions.answered(state.subscriptions, id, outcome)
      |> advance(State(..state, held:), _)
    }
    Ok(Pending(Caller(reply), _)) -> {
      process.send(reply, completed(state, outcome))
      Ok(forget(state, id))
    }
    Ok(Pending(Opener, _)) -> opened(forget(state, id), id, outcome)
  }
}

/// A request's answer. Albedo declares only the extensions it understands and
/// no interactive capability, so a server asking for input (2026-07-28
/// basic/patterns/mrtr) cannot be served. A rejection is told as `told` says.
fn completed(
  state: State,
  outcome: Result(Dynamic, Rejection),
) -> Result(Dynamic, Failure) {
  case outcome {
    Error(rejection) ->
      Error(told(state, Rejected(rejection.code, rejection.message)))
    Ok(value) ->
      case decode.run(value, decode.at(["resultType"], decode.string)) {
        Ok("input_required") ->
          Error(Invalid("the MCP server asked for input albedo cannot give"))
        _ -> Ok(value)
      }
  }
}

/// The answer to `server/discover` or `initialize`.
fn opened(
  state: State,
  id: Int,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, StartError) {
  case state.opening {
    Some(Opening(probe: Some(probe), ..)) if probe == id -> {
      let state =
        update_opening(state, fn(opening) { Opening(..opening, probe: None) })
      discovered(state, outcome)
    }
    Some(Opening(handshake: Sent(handshake), ..) as opening)
      if handshake == id
    -> initialized(state, opening, outcome)
    _ -> Ok(state)
  }
}

fn discovered(
  state: State,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, StartError) {
  case protocol.evaluate_discover(outcome) {
    protocol.ReadyModern(version, opened) ->
      ready(state, Modern(version), opened)
    protocol.RetryModern(version) -> reprobe(state, version)
    protocol.FallbackHandshake -> handshake(state)
    protocol.DiscoverFailed(reason) -> Error(Failed(reason, mcp_check.Refused))
    protocol.Incompatible(reason) ->
      Error(Failed(reason, mcp_check.Incompatible))
  }
}

/// Probes again at `version`, once: a server that refuses a version it lists
/// a second time fails the start rather than being probed until it gives in.
fn reprobe(state: State, version: String) -> Result(State, StartError) {
  case state.opening {
    Some(Opening(reprobed: False, ..)) ->
      update_opening(state, fn(opening) { Opening(..opening, reprobed: True) })
      |> probe(version)
    _ ->
      Error(Failed(
        "the MCP server refused protocol "
          <> version
          <> " though it lists it as supported",
        mcp_check.Incompatible,
      ))
  }
}

/// Sends `initialize`, unless it already went out.
fn handshake(state: State) -> Result(State, StartError) {
  case state.opening {
    Some(Opening(handshake: Declined(failure), ..)) -> Error(failure)
    Some(Opening(handshake: Unsent, ..)) -> {
      let params = protocol.initialize_params()
      let id = state.next_id
      use state <- result.map(send_request(
        state,
        Opener,
        "initialize",
        params,
        [],
        [],
        state.startup_ms,
        None,
        None,
      ))
      update_opening(state, fn(opening) {
        Opening(..opening, handshake: Sent(id))
      })
    }
    _ -> Ok(state)
  }
}

fn initialized(
  state: State,
  opening: Opening,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, StartError) {
  case protocol.evaluate_initialize(outcome), opening.probe {
    // A stdio probe still open may yet be answered by a modern server, until
    // the start's deadline; then the start fails with this refusal.
    Error(#(reason, kind)), Some(probe) -> {
      let state =
        update_opening(state, fn(opening) {
          Opening(..opening, handshake: Declined(Failed(reason, kind)))
        })
      let left = opening.deadline - albedo_clock.monotonic_ms()
      Ok(wait_again(state, probe, int.max(0, left)))
    }
    Error(#(reason, kind)), None -> Error(Failed(reason, kind))
    Ok(#(version, opened)), probe ->
      finish_initialize(state, version, opened, probe)
  }
}

fn finish_initialize(
  state: State,
  version: String,
  opened: Dynamic,
  probe: Option(Int),
) -> Result(State, StartError) {
  let state = case probe {
    Some(probe) -> forget(state, probe)
    None -> state
  }
  let state =
    update_opening(state, fn(opening) {
      Opening(..opening, probe: None, handshake: Unsent)
    })
  case state.link {
    Web(..) -> {
      let state =
        State(..state, era: Some(Legacy(version)))
        |> update_opening(fn(opening) {
          Opening(..opening, announcing: Some(opened))
        })
      notify(state, "notifications/initialized", [])
    }
    Pipe(_) | Wire(_) -> {
      use state <- result.try(ready(state, Legacy(version), opened))
      notify(state, "notifications/initialized", [])
    }
  }
}

/// Reports the client started, drops the opening request still waiting, and
/// opens the server's own stream.
fn ready(state: State, era: Era, opened: Dynamic) -> Result(State, StartError) {
  use opening <- result.try(option.to_result(
    state.opening,
    lost("the MCP client is not opening"),
  ))
  let modern = case era {
    Modern(_) -> True
    Legacy(_) -> False
  }
  process.send(opening.started, Ok(#(state.subject, opened, modern)))
  let capabilities = protocol.declared(opened)
  let state = case opening.probe {
    Some(id) -> forget(state, id)
    None -> state
  }
  let state = case opening.handshake {
    Sent(id) -> forget(state, id)
    _ -> state
  }
  let state =
    State(..state, opening: None, era: Some(era), capabilities: capabilities)
  let web = case state.link {
    Web(..) -> True
    Pipe(_) | Wire(_) -> False
  }
  case protocol.own_stream(era, web, capabilities) {
    protocol.NoStream -> Ok(state)
    protocol.ListChanges -> subscribe(state, 0)
    protocol.SessionStream -> Ok(listen(state, 0))
  }
}

/// Asks a modern server for its list changes with `subscriptions/listen`
/// (2026-07-28 basic/patterns/subscriptions), the `failures`th attempt in a
/// row. Over stdio the notifications arrive on the one channel; over HTTP a
/// worker holds the stream.
fn subscribe(state: State, failures: Int) -> Result(State, StartError) {
  case state.link {
    Web(..) -> Ok(listen(state, failures))
    Pipe(_) | Wire(_) -> {
      let #(state, frame, _) = subscription(state, failures)
      send(state, None, frame, [], 10_000)
    }
  }
}

/// Opens the list-change subscription in place of the one before it, the
/// `failures`th attempt in a row: the state that holds it, its
/// `subscriptions/listen` request, and that request's HTTP headers.
fn subscription(
  state: State,
  failures: Int,
) -> #(State, StringTree, List(#(String, String))) {
  let id = state.next_id
  let ask = Unacknowledged(id, failures)
  albedo_clock.send_after(state.subject, acknowledge_ms, ask)
  let #(frame, headers) =
    protocol.subscription(state.era, state.capabilities, id, state.session)
  let asked = protocol.list_flags(state.capabilities)
  let subscriptions =
    client_subscriptions.listing(state.subscriptions, id, asked)
  #(State(..state, next_id: id + 1, subscriptions:), frame, headers)
}

/// Opens the stream an HTTP server sends its own messages on: the GET
/// stream of a 2025-11-25 session (basic/transports, "Listening for Messages
/// from the Server") or a modern server's `subscriptions/listen`.
fn listen(state: State, failures: Int) -> State {
  case state.link {
    Pipe(_) | Wire(_) -> state
    Web(..) -> {
      let #(how, headers, state) = case state.era {
        Some(Modern(_)) -> {
          let id = state.next_id
          let #(state, frame, headers) = subscription(state, failures)
          #(http.Subscribe(frame, id), headers, state)
        }
        _ -> #(http.Get(state.last_event), [], state)
      }
      let ended = fn(end) { Listened(process.self(), end) }
      case stream(state, how, headers, http.max_message_bytes, ended) {
        Some(worker) -> State(..state, listener: Listening(worker, failures))
        None -> state
      }
    }
  }
}

/// Opens a resource subscription asking the server to watch `uris`, the
/// `failures`th attempt in a row: over HTTP on a stream of its own, over
/// stdio on the one channel.
fn open_resources(
  state: State,
  uris: List(String),
  failures: Int,
) -> Result(State, StartError) {
  let id = state.next_id
  let ask = Unacknowledged(id, failures)
  albedo_clock.send_after(state.subject, acknowledge_ms, ask)
  let #(frame, headers) =
    protocol.resource_subscription(state.era, uris, id, state.session)
  let state = State(..state, next_id: id + 1)
  let how = http.Subscribe(frame, id)
  let worker =
    stream(state, how, headers, http.max_message_bytes, Watched(id, _))
  let subscriptions =
    client_subscriptions.opened(state.subscriptions, id, uris, worker)
  let state = State(..state, subscriptions:)
  case worker {
    Some(_) -> Ok(state)
    None -> send(state, None, frame, [], 10_000)
  }
}

/// Over HTTP, starts a worker that holds the stream `how` opens, reading
/// messages of at most `limit` bytes, and tells this client how it `ended`.
/// A byte channel has no streams of its own.
fn stream(
  state: State,
  how: http.Listen,
  headers: List(#(String, String)),
  limit: Int,
  ended: fn(http.StreamEnd) -> Message,
) -> Option(Pid) {
  case state.link {
    Pipe(_) | Wire(_) -> None
    Web(url, base, auth, session) -> {
      let headers = protocol.post_headers(base, session, state.era, headers)
      let in_session = session != None
      let owner = state.subject
      let sink = sink(owner, None)
      Some(
        spawn_routed(fn() {
          let auth_callbacks =
            option.map(auth, fn(auth) { #(auth.token, auth.challenged) })
          let stream = fn(headers) {
            http.listen(url, headers, how, in_session, sink, limit)
          }
          let result =
            protocol.authorized_stream(auth_callbacks, headers, stream)
          process.send(owner, case result {
            Ok(end) -> ended(end)
            Error(reason) -> StreamDenied(reason)
          })
        }),
      )
    }
  }
}

/// A linked worker on the client's route.
fn spawn_routed(run: fn() -> Nil) -> Pid {
  network_context.spawn(run)
}

/// Reconnects a stream that dropped, after the wait the server asked for
/// and at least one that doubles with each attempt that heard nothing. The
/// list-change subscription it carried ended with it.
fn listened(
  state: State,
  worker: Pid,
  end: http.StreamEnd,
) -> Result(State, StartError) {
  case state.listener {
    Listening(current, failures) if current == worker -> {
      let subscriptions = client_subscriptions.lists_closed(state.subscriptions)
      protocol.evaluate_stream_end(
        end,
        failures,
        max_listen_failures,
        max_listen_wait_ms,
      )
      |> reconnect(State(..state, subscriptions:), _)
    }
    _ -> Ok(state)
  }
}

/// Closes the list-change stream, if one is open, and asks for the list
/// changes again after the backoff, the `failures`th attempt in a row.
fn relist(state: State, failures: Int) -> Result(State, StartError) {
  case state.listener {
    Listening(worker, _) -> stop_worker(worker)
    _ -> Nil
  }
  protocol.reopen(
    state.last_event,
    failures,
    None,
    max_listen_failures,
    max_listen_wait_ms,
  )
  |> reconnect(state, _)
}

/// Stops a linked worker without ending this client with it.
fn stop_worker(worker: Pid) -> Nil {
  albedo_process.unlink_and_kill(worker)
}

fn reconnect(
  state: State,
  decision: protocol.ListenDecision,
) -> Result(State, StartError) {
  case decision {
    protocol.StopListening -> Ok(State(..state, listener: Silent))
    protocol.StreamSessionEnded ->
      Error(lost("the MCP server ended the session"))
    protocol.Reconnect(last_event, failures, wait) -> {
      albedo_clock.send_after(state.subject, wait, Relisten)
      Ok(State(..state, last_event:, listener: Waiting(failures)))
    }
  }
}

fn posted(
  state: State,
  id: Option(Int),
  outcome: http.Outcome,
) -> Result(State, StartError) {
  let probing = case state.opening, id {
    Some(Opening(probe: Some(probe), ..)), Some(id) ->
      probe == id && dict.has_key(state.pending, id)
    _, _ -> False
  }
  case protocol.evaluate_posted(outcome, id, probing) {
    protocol.PostSessionGone -> Error(lost("the MCP server ended the session"))
    protocol.PostAnnounced -> announced(state, outcome)
    protocol.PostFallback(id) ->
      forget(state, id)
      |> update_opening(fn(opening) { Opening(..opening, probe: None) })
      |> handshake
    protocol.PostFailed(id, reason, kind) ->
      fail(state, id, Failed(reason, kind))
    protocol.PostTimedOut(id) -> expire(state, id)
  }
}

/// Reports the client ready once the server took `notifications/initialized`.
fn announced(state: State, outcome: http.Outcome) -> Result(State, StartError) {
  case state.opening, state.era, outcome {
    Some(Opening(announcing: Some(opened), ..)),
      Some(Legacy(version)),
      http.Finished
    -> ready(state, Legacy(version), opened)
    Some(Opening(announcing: Some(_), ..)), _, http.Finished ->
      Error(lost("the MCP client lost its legacy protocol version"))
    Some(Opening(announcing: Some(_), ..)), _, http.TimedOut ->
      Error(Failed("the MCP server timed out", mcp_check.TimedOut))
    Some(Opening(announcing: Some(_), ..)), _, http.Failed(reason) ->
      Error(lost(reason))
    Some(Opening(announcing: Some(_), ..)), _, http.Unreadable(reason) ->
      Error(Failed(reason, mcp_check.Malformed))
    Some(Opening(announcing: Some(_), ..)), _, http.Refused(status) ->
      Error(Failed(
        "the MCP server refused notifications/initialized with HTTP "
          <> int.to_string(status),
        mcp_check.Refused,
      ))
    _, _, _ -> Ok(state)
  }
}

/// Fails one request whose POST ended without its response for `failure`.
fn fail(
  state: State,
  id: Int,
  failure: StartError,
) -> Result(State, StartError) {
  case dict.get(state.pending, id) {
    Error(Nil) -> Ok(state)
    Ok(Pending(Caller(reply), _)) -> {
      process.send(reply, Error(told(state, Lost(failure.reason))))
      Ok(forget(state, id))
    }
    Ok(Pending(Opener, _)) -> Error(failure)
  }
}

/// The connection ended for `reason`, as a broken one does.
fn lost(reason: String) -> StartError {
  Failed(reason, mcp_check.Unreachable)
}

/// Stops every worker, answers every waiting request and closes the
/// transport. The workers go first: a caller told that the start failed
/// kills the client, and must not cut its stopping short.
fn shut(state: State, failure: StartError) -> Nil {
  let lost = told(state, Lost(failure.reason))
  held_requests.shut(state.held, Error(lost))
  case state.listener {
    Listening(worker, _) -> albedo_process.unlink_and_kill(worker)
    _ -> Nil
  }
  client_subscriptions.streams(state.subscriptions)
  |> list.each(stop_worker)
  client_posts.stop_all(state.posts)
  dict.each(state.pending, fn(_, pending) {
    case pending.waiter {
      Caller(reply) -> process.send(reply, Error(lost))
      Opener -> Nil
    }
  })
  case state.opening {
    Some(opening) ->
      process.send(
        opening.started,
        Error(finished(failure, withheld_by(state))),
      )
    None -> Nil
  }
  case state.link, state.era {
    Pipe(port), _ -> close_port(port)
    Wire(socket), _ -> unix_socket.close(socket)
    Web(url, headers, auth, Some(session)), era -> {
      let _deleted =
        buffered.send(
          network_context.connection_options(),
          "DELETE",
          url,
          protocol.post_headers(headers, Some(session), era, [])
            |> protocol.bearer(current_token(auth)),
          None,
          buffered.Timeouts(delete_ms, delete_ms),
          follow_redirects: False,
        )
      Nil
    }
    Web(..), _ -> Nil
  }
}

/// The connection after a channel took the frame, or ended because its peer
/// is no longer reading.
fn sent(
  written: Result(Nil, String),
  state: State,
) -> Result(State, StartError) {
  case written {
    Ok(Nil) -> Ok(state)
    Error(_) -> Error(lost("the MCP server stopped reading"))
  }
}

/// Closing the port closes the server's stdin, which ends it.
fn close_port(port: Port) -> Nil {
  albedo_ports.close(port)
}

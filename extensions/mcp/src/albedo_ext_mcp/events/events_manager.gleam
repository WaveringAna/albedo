//// Daemon-owned delivery loops. One linked worker per (session, server)
//// shares a transport across its subscriptions and survives session/kernel
//// idleness. The manager reads which pairs are due once a tick and wakes
//// their workers; a worker with nothing due waits without reading storage.
//// The store's supervisor owner stops the manager before storage closes.
////
//// A pair's server is a configured one or one its session's editor
//// supplies. While the editor supplies no server of that name, as after a
//// daemon restart until it attaches again, the pair has no worker and its
//// subscriptions say they wait for the editor, without counting a failure.
//// When a session prepares with its editor's servers, `editor_changed` wakes
//// the workers of its editor pairs at once, so a server the editor dropped or
//// replaced stops delivering before anything of it is due.
////
//// A subscription whose event type offers push keeps one `events/stream`
//// open, chosen again each time it opens. What the stream sends settles
//// through the same ledger path as a polled batch, so the cursor,
//// deduplication, filters, pauses and backoff behave alike. While a stream
//// is healthy every message moves its subscription's next due time to when
//// the stream would count as dead; a stream that ends or goes silent fails
//// the subscription like a lost poll and opens again from the saved cursor
//// once due. While a filtered subscription's batch waits for its kernel's
//// decision, its stream stays open but unread, and what it sent meanwhile
//// settles once the decision commits. A stream whose event type has no
//// replay flags a gap on its subscription when it breaks.

import albedo_bytes/digest
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/leases.{type Leases}
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/identity
import albedo_ext_mcp/servers/origin.{type Origin, type Source}
import albedo_process
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/network_context
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const tick_ms = 1000

const startup_timeout_ms = 5000

/// How long a worker waits in the lease queue before leaving its poll due.
const claim_timeout_ms = 60_000

/// How long a worker with nothing due waits before it rereads its
/// subscriptions, so one whose subscriptions are gone closes its connection.
const idle_ms = 60_000

/// How often a worker rereads its subscriptions while a push subscription's
/// batch waits for its filter's decision.
const decision_ms = 1000

/// The longest jitter a failed push subscription waits past its backoff.
const max_jitter_ms = 3000

/// How long the manager waits before asking a suspended session's standing
/// again.
const suspended_ms = 60_000

/// How often every subscribed session's standing is asked, so an ended
/// session's paused subscriptions, which are never due, are removed too.
const sweep_ms = 600_000

/// Most network steps allowed at once, across every worker.
const max_network_leases = 8

/// The error a server answers when a request's mirrored headers no longer
/// match its `inputSchema`.
const header_mismatch = -32_020

const invalid_params = -32_602

const not_found = -32_023

const unsupported = -32_026

pub opaque type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
  /// The session prepared with its editor's servers, which may differ from
  /// those its workers hold.
  EditorChanged(session: String)
  /// A linked worker (or linked parent) exited.
  WorkerExited(process.ExitMessage)
}

/// A running manager. A supervisor's restart starts another, which
/// `start` announces again.
pub opaque type Manager {
  Manager(subject: Subject(Message))
}

/// Wake the workers of `session`'s editor pairs to read their servers again.
/// Nothing happens once the manager is down.
pub fn editor_changed(manager: Manager, session: String) -> Nil {
  process.send(manager.subject, EditorChanged(session))
}

pub type Host {
  Host(
    storage: storage.Storage,
    inbox: input.Inbox,
    deliverable: events_ledger.Deliverable,
    events: sdk_kernel.Events,
  )
}

/// Whether a session's subscriptions are polled.
pub type Standing {
  /// The session selects MCP and can take input.
  Polling
  /// Not polled for now: MCP is disabled for it, or it is moving.
  Suspended
  /// Closed for good: its subscriptions are removed.
  Ended
}

pub type Seams {
  Seams(
    /// Whether a server is configured or its editor supplies it now, read
    /// without opening its definition.
    supplied: fn(Origin) -> Bool,
    config: fn(Origin) -> Result(events_config.Config, events_config.Missing),
    /// A session's standing for the subscriptions to servers from a source.
    standing: fn(String, Source) -> Standing,
    /// Post an event frame to a session's kernel, given the session, the
    /// frame's name, and its typed JSON payload: `sdk_kernel.Events.post`.
    post: fn(String, String, json.Json) -> Result(Nil, String),
  )
}

type State {
  State(
    host: Host,
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Pair, Worker),
    /// The network leases its workers poll under.
    leases: Leases,
    /// Suspended sessions, with the source their standing was asked for, and
    /// the monotonic time it is next asked.
    suspended: Dict(#(String, Source), Int),
    /// The monotonic time of the next sweep for ended sessions.
    sweep_at: Int,
    /// Per-pair crash count and earliest monotonic retry time after an
    /// abnormal worker exit, preventing tight respawn loops.
    crash_backoff: Dict(Pair, #(Int, Int)),
    /// Spawns a worker linked to the manager.
    spawn: fn(fn() -> Nil) -> Pid,
  )
}

/// A (session, server) pair; each has at most one worker.
type Pair =
  #(String, Origin)

type Worker {
  Worker(pid: Pid, wake: Subject(Nil))
}

/// What a worker's loop keeps.
type Context {
  Context(
    host: Host,
    seams: Seams,
    manager: Subject(Message),
    pair: Pair,
    wake: Subject(Nil),
  )
}

/// A subscription's open push stream, the subscription as last read, and
/// the monotonic time the stream counts as dead without another message.
/// `withdrawn` says the stream was opened again after the server withdrew
/// the subscription's event type and has delivered no occurrence since.
type Streaming {
  Streaming(
    stream: events_wire.Stream,
    sub: events_ledger.Subscription,
    dead_at: Int,
    withdrawn: Bool,
  )
}

/// What became of a stream after it delivered.
type Delivered {
  /// It stays open.
  Open(Streaming)
  /// It closed, and its subscription is settled.
  Shut
  /// The server ended it because its event type was removed or changed in
  /// place (NotFound or Unsupported), so the subscription is checked against
  /// the event types the server lists now.
  Withdrawn(Streaming, client.Failure)
}

/// What one request for a subscription got, in the mode the event types
/// listed when it was sent give it.
type Attempt {
  /// A stream it opened, and the confirmation as a batch.
  Opened(#(events_wire.Stream, events_wire.Batch))
  /// A polled batch.
  Polled(events_wire.Batch)
}

/// A worker's open streams, by subscription id.
type Streams =
  Dict(String, Streaming)

/// What a worker's wait ended with.
type Wait {
  Woken
  Heard(id: String, message: client.Streamed)
  Lapsed
}

/// A worker's persistent client with the descriptors it last listed, and the
/// `events_config.Config.connection` it was opened with.
type Connected {
  Connected(
    definition: String,
    endpoint: endpoint.Endpoint,
    descriptors: List(events_wire.Descriptor),
    changed: Subject(Nil),
  )
}

/// Start the manager, which hands itself to `announce` once it runs, so
/// the caller can wake it as `editor_changed` does.
pub fn start(
  host: Host,
  standing: fn(String, Source) -> Standing,
  editor: events_config.Editor,
  announce: fn(Manager) -> Nil,
) -> Result(actor.Started(Manager), actor.StartError) {
  start_at(
    host,
    Seams(
      events_config.is_supplied(_, editor),
      events_config.read(_, editor),
      standing,
      host.events.post,
    ),
    network_context.spawn,
    announce,
  )
}

/// Replace settings/selection reads and the kernel's frame posting, not the
/// poll or inbox, in in-process tests.
pub fn start_with(
  host: Host,
  seams: Seams,
) -> Result(actor.Started(Manager), actor.StartError) {
  start_spawning(host, seams, network_context.spawn)
}

/// `start_with`, with each worker spawned by `spawn`, so a test can hold one
/// back.
pub fn start_spawning(
  host: Host,
  seams: Seams,
  spawn: fn(fn() -> Nil) -> Pid,
) -> Result(actor.Started(Manager), actor.StartError) {
  start_at(host, seams, spawn, fn(_) { Nil })
}

fn start_at(
  host: Host,
  seams: Seams,
  spawn: fn(fn() -> Nil) -> Pid,
  announce: fn(Manager) -> Nil,
) -> Result(actor.Started(Manager), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.trap_exits(True)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(WorkerExited)
    process.send(self, Tick)
    announce(Manager(self))
    Ok(
      actor.initialised(State(
        host,
        seams,
        self,
        dict.new(),
        leases.new(max_network_leases),
        dict.new(),
        albedo_clock.monotonic_ms(),
        dict.new(),
        spawn,
      ))
      |> actor.selecting(selector)
      |> actor.returning(Manager(self)),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Claim(worker, reply) ->
      actor.continue(
        State(..state, leases: leases.claim(state.leases, worker, reply)),
      )
    Release(worker) ->
      actor.continue(
        State(..state, leases: leases.release(state.leases, worker)),
      )
    Tick -> tick(state)
    EditorChanged(session) -> actor.continue(editor_changed_in(state, session))
    WorkerExited(exit) -> worker_exited(state, exit)
  }
}

/// Isolate abnormal worker exits so one failing pair logs and backs off
/// without killing sibling workers or the manager. Non-worker abnormal exits
/// (such as supervisor shutdown) still stop the manager.
fn worker_exited(
  state: State,
  exit: process.ExitMessage,
) -> actor.Next(State, Message) {
  let found =
    dict.to_list(state.workers)
    |> list.find(fn(entry) { { entry.1 }.pid == exit.pid })
  case found, exit.reason {
    Ok(#(pair, _)), process.Normal ->
      actor.continue(
        State(
          ..state,
          workers: dict.delete(state.workers, pair),
          crash_backoff: dict.delete(state.crash_backoff, pair),
        ),
      )
    Ok(#(pair, _)), reason -> {
      log.error(
        "MCP Events worker for "
        <> { pair.1 }.server
        <> " crashed: "
        <> endpoint.exit_summary(reason),
      )
      let crashes = case dict.get(state.crash_backoff, pair) {
        Ok(#(previous, _)) -> previous + 1
        Error(Nil) -> 1
      }
      let retry_at =
        albedo_clock.monotonic_ms()
        + albedo_clock.delay_ms(endpoint.crash_backoff_ms(crashes))
      actor.continue(
        State(
          ..state,
          workers: dict.delete(state.workers, pair),
          crash_backoff: dict.insert(state.crash_backoff, pair, #(
            crashes,
            retry_at,
          )),
        ),
      )
    }
    Error(Nil), process.Normal -> actor.continue(state)
    Error(Nil), _ -> actor.stop()
  }
}

/// Wakes the workers of `session`'s editor pairs. A pair whose worker ended
/// while the editor was away starts now, not when its subscriptions are next
/// due.
fn editor_changed_in(state: State, session: String) -> State {
  dict.each(state.workers, fn(pair, worker) {
    case pair.1 {
      origin.EditorServer(session: owner, ..) if owner == session ->
        process.send(worker.wake, Nil)
      _ -> Nil
    }
  })
  let state =
    State(
      ..state,
      crash_backoff: dict.filter(state.crash_backoff, fn(pair, _) {
        case pair.1 {
          origin.EditorServer(session: owner, ..) -> owner != session
          origin.ConfiguredServer(_) -> True
        }
      }),
    )
  events_ledger.reattach(
    state.host.storage,
    session,
    events_config.detached,
    albedo_clock.system_ms(),
  )
  |> result.unwrap([])
  |> list.fold(state, fn(state, server) { restart(state, #(session, server)) })
}

/// Starts `pair` unless a live worker serves it.
fn restart(state: State, pair: Pair) -> State {
  case dict.get(state.workers, pair) {
    Ok(worker) ->
      case process.is_alive(worker.pid) {
        True -> state
        False ->
          wake_pair(
            State(..state, workers: dict.delete(state.workers, pair)),
            pair,
          )
      }
    Error(Nil) -> wake_pair(state, pair)
  }
}

fn tick(state: State) -> actor.Next(State, Message) {
  let workers =
    dict.filter(state.workers, fn(_, worker) { process.is_alive(worker.pid) })
  let now = albedo_clock.monotonic_ms()
  let suspended = dict.filter(state.suspended, fn(_, until) { until > now })
  // A failed read retains the live workers; each rereads before it polls.
  let due =
    events_ledger.due_pairs(state.host.storage, albedo_clock.system_ms())
    |> result.unwrap([])
  let state = list.fold(due, State(..state, workers:, suspended:), wake_pair)
  let state = sweep(state, now)
  let _timer = albedo_clock.send_after(state.self, tick_ms, Tick)
  actor.continue(State(..state, leases: leases.sweep(state.leases)))
}

fn sweep(state: State, now: Int) -> State {
  use <- bool.guard(when: now < state.sweep_at, return: state)
  let storage = state.host.storage
  events_ledger.sessions(storage)
  |> result.unwrap([])
  |> list.each(fn(session) {
    case state.seams.standing(session, origin.Configured) {
      Ended -> {
        let _ended = events_ledger.end_session(storage, session)
        Nil
      }
      Polling | Suspended -> Nil
    }
  })
  State(..state, sweep_at: now + albedo_clock.delay_ms(sweep_ms))
}

/// Wake the due pair's worker, or start one if its session is polled and
/// its server can be opened.
fn wake_pair(state: State, pair: Pair) -> State {
  let #(session, server) = pair
  let standing = #(session, origin.source(server))
  let backed_off = case dict.get(state.crash_backoff, pair) {
    Ok(#(_, retry_at)) -> retry_at > albedo_clock.monotonic_ms()
    Error(Nil) -> False
  }
  use <- bool.guard(when: backed_off, return: state)
  case dict.get(state.workers, pair), dict.has_key(state.suspended, standing) {
    Ok(worker), _ -> {
      process.send(worker.wake, Nil)
      state
    }
    Error(Nil), True -> state
    Error(Nil), False ->
      case state.seams.standing(session, origin.source(server)) {
        Polling -> start_pair(state, pair)
        Suspended ->
          State(
            ..state,
            suspended: dict.insert(
              state.suspended,
              standing,
              albedo_clock.monotonic_ms() + albedo_clock.delay_ms(suspended_ms),
            ),
          )
        Ended -> {
          let _ended = events_ledger.end_session(state.host.storage, session)
          State(..state, crash_backoff: dict.delete(state.crash_backoff, pair))
        }
      }
  }
}

/// Start the pair's worker, unless its editor supplies no such server: then
/// its subscriptions that do not say so yet do, such as one resumed since,
/// and the pair is asked again each tick.
fn start_pair(state: State, pair: Pair) -> State {
  case state.seams.supplied(pair.1) {
    False -> {
      detach(state.host, pair)
      state
    }
    True ->
      case spawn_worker(state, pair) {
        Ok(worker) ->
          State(..state, workers: dict.insert(state.workers, pair, worker))
        Error(Nil) -> state
      }
  }
}

/// Marks the pair's subscriptions as waiting for the editor; one that
/// already says so is not written again.
fn detach(host: Host, pair: Pair) -> Nil {
  let _marked =
    events_ledger.wait(host.storage, pair.0, pair.1, events_config.detached)
  Nil
}

fn spawn_worker(state: State, pair: Pair) -> Result(Worker, Nil) {
  let State(host:, seams:, self: manager, spawn:, ..) = state
  use #(pid, wake) <- result.map(
    albedo_process.start_linked_worker(spawn, startup_timeout_ms, fn(wake) {
      loop(Context(host, seams, manager, pair, wake), None, dict.new())
    }),
  )
  Worker(pid, wake)
}

/// Poll the pair's due subscriptions and keep its push streams open, then
/// wait for the manager's next wake or what a stream sends, until none remain,
/// the session is no longer polled, or its editor no longer supplies the
/// server. The server is read once a pass, so what the pass does follows one
/// reading of it.
fn loop(context: Context, held: Option(Connected), streams: Streams) -> Nil {
  let #(session, server) = context.pair
  case events_ledger.polling(context.host.storage, session, server) {
    Error(_) -> rest(context, held, streams, look_again(False))
    Ok([]) -> close_all(held, streams)
    Ok(subscriptions) ->
      case context.seams.standing(session, origin.source(server)) {
        Polling ->
          case context.seams.config(server) {
            Error(events_config.Detached) -> {
              detach(context.host, context.pair)
              close_all(held, streams)
            }
            config -> {
              let #(held, streams) =
                pass(context, config, subscriptions, held, streams)
              let deciding = list.any(subscriptions, awaits_decision(_, held))
              rest(context, held, streams, look_again(deciding))
            }
          }
        Suspended | Ended -> close_all(held, streams)
      }
  }
}

/// When the worker reads its subscriptions again without a wake: soon while
/// a push subscription's batch waits for its filter, whose decision commits
/// elsewhere and wakes nobody, so its stream is read again promptly.
fn look_again(deciding: Bool) -> Int {
  let wait = case deciding {
    True -> decision_ms
    False -> idle_ms
  }
  albedo_clock.monotonic_ms() + albedo_clock.delay_ms(wait)
}

/// Whether a push subscription's batch waits for its filter's decision.
fn awaits_decision(
  sub: events_ledger.Subscription,
  held: Option(Connected),
) -> Bool {
  option.is_some(sub.pending) && pushes(held, sub)
}

/// Wait until `until` for the manager's wake or a stream's message, and
/// settle what streams send as it arrives.
fn rest(
  context: Context,
  held: Option(Connected),
  streams: Streams,
  until: Int,
) -> Nil {
  case wait(context, streams, until) {
    Woken -> {
      drain(context.wake)
      loop(context, held, streams)
    }
    Lapsed -> loop(context, held, lapse(context, streams))
    Heard(id, message) ->
      case dict.get(streams, id) {
        Error(Nil) -> rest(context, held, streams, until)
        Ok(streaming) ->
          heard(context, held, streams, until, id, streaming, message)
      }
  }
}

/// Settle one message the stream `id` sent, then wait on, or read the
/// subscriptions again once the stream closed or its batch waits for a
/// decision.
fn heard(
  context: Context,
  held: Option(Connected),
  streams: Streams,
  until: Int,
  id: String,
  streaming: Streaming,
  message: client.Streamed,
) -> Nil {
  case delivered(context, streaming, message) {
    Open(streaming) -> {
      let streams = dict.insert(streams, id, streaming)
      case undecided(streaming) {
        True -> loop(context, held, streams)
        False -> rest(context, held, streams, until)
      }
    }
    Shut -> loop(context, held, dict.delete(streams, id))
    Withdrawn(streaming, failure) -> {
      let streams = dict.delete(streams, id)
      let #(held, streams) =
        rediscover(context, held, streams, streaming, failure)
      loop(context, held, streams)
    }
  }
}

fn wait(context: Context, streams: Streams, until: Int) -> Wait {
  let reading = dict.filter(streams, fn(_, streaming) { !undecided(streaming) })
  let deadline =
    dict.fold(reading, until, fn(deadline, _, streaming) {
      int.min(deadline, streaming.dead_at)
    })
  let selector =
    dict.fold(
      reading,
      process.new_selector()
        |> process.select_map(context.wake, fn(_) { Woken }),
      fn(selector, id, streaming) {
        events_wire.select(selector, streaming.stream, Heard(id, _))
      },
    )
  process.selector_receive(
    selector,
    int.max(deadline - albedo_clock.monotonic_ms(), 0),
  )
  |> result.unwrap(Lapsed)
}

/// Wakes that arrived during a pass ask for one more pass, not one each.
fn drain(wake: Subject(Nil)) -> Nil {
  case process.receive(wake, 0) {
    Ok(Nil) -> drain(wake)
    Error(Nil) -> Nil
  }
}

/// Run one network step while holding a manager lease. Error when no lease
/// came in time, so the step did not run.
fn leased(manager: Subject(Message), run: fn() -> a) -> Result(a, Nil) {
  leases.hold(manager, Claim, Release, claim_timeout_ms, run)
}

fn close(held: Option(Connected)) -> Nil {
  case held {
    Some(connection) -> endpoint.close(connection.endpoint)
    None -> Nil
  }
}

/// Close the connection, which ends every stream on it.
fn close_all(held: Option(Connected), streams: Streams) -> Nil {
  close(held)
  let _dropped = dropped(streams)
  Nil
}

/// Forget the streams of a connection that closed, dropping what they sent.
fn dropped(streams: Streams) -> Streams {
  dict.each(streams, fn(_, streaming) { events_wire.discard(streaming.stream) })
  dict.new()
}

fn pass(
  context: Context,
  config: Result(events_config.Config, events_config.Missing),
  subscriptions: List(events_ledger.Subscription),
  held: Option(Connected),
  streams: Streams,
) -> #(Option(Connected), Streams) {
  let now = albedo_clock.system_ms()
  let #(subscriptions, stale) = case config {
    Ok(config) ->
      bound(context, config, subscriptions)
      |> list.partition(fn(sub) { sub.fingerprint == config.fingerprint })
    Error(_) -> #(subscriptions, [])
  }
  // A filter's pending batch or a backoff leaves one undue, but it was saved
  // against another server all the same.
  fail(context.host, stale, client.Invalid(events_ledger.configuration_changed))
  let #(held, streams, closed) = current(context, config, held, streams)
  let streams = kept(streams, subscriptions, now)
  let due =
    list.filter(subscriptions, fn(sub) {
      needs_network(sub, held, streams, now)
      || { list.contains(closed, sub.id) && reopens(sub, now) }
    })
  case due, config {
    [], _ -> #(held, streams)
    _, Error(missing) -> {
      fail(context.host, due, client.Lost(events_config.missing_text(missing)))
      close(held)
      #(None, broken(context, streams))
    }
    _, Ok(config) -> serve(context, config, subscriptions, due, held, streams)
  }
}

/// `subscriptions`, each unbound one that moved here bound to the server
/// `config` reads, as a fresh subscribe would save it. One that cannot be
/// bound now is left out of this pass.
fn bound(
  context: Context,
  config: events_config.Config,
  subscriptions: List(events_ledger.Subscription),
) -> List(events_ledger.Subscription) {
  list.filter_map(subscriptions, fn(sub) {
    case sub.fingerprint == events_ledger.unbound {
      False -> Ok(sub)
      True ->
        events_ledger.bind(context.host.storage, sub, config.fingerprint)
        |> result.replace_error(Nil)
    }
  })
}

/// The connection and streams that still serve the server as `config` reads
/// it now, and the subscriptions whose streams closed. A connection opened
/// for another definition closes with its streams, so their subscriptions
/// open again at once over the connection `connect` opens in its place.
fn current(
  context: Context,
  config: Result(events_config.Config, events_config.Missing),
  held: Option(Connected),
  streams: Streams,
) -> #(Option(Connected), Streams, List(String)) {
  case config, held {
    Ok(config), Some(connection) if connection.definition != config.connection -> {
      dict.each(streams, fn(_, streaming) {
        events_wire.close(streaming.stream, "the MCP server changed")
        lost(context, streaming)
      })
      close(held)
      #(None, dict.new(), dict.keys(streams))
    }
    _, _ -> #(held, streams, [])
  }
}

/// The streams to keep, each with its subscription as just read. One whose
/// subscription is gone, paused, or due again closes; a due one opens again
/// from its saved cursor, as a due poll asks again.
fn kept(
  streams: Streams,
  subscriptions: List(events_ledger.Subscription),
  now: Int,
) -> Streams {
  dict.fold(streams, dict.new(), fn(kept, id, streaming) {
    case list.find(subscriptions, fn(sub) { sub.id == id }) {
      Ok(sub) if sub.next_at > now -> {
        let streaming = Streaming(..streaming, sub:)
        // One left unread while its filter decides cannot fall silent.
        let silent_at = case undecided(streaming) {
          True -> dead_at(streaming.stream)
          False -> streaming.dead_at
        }
        dict.insert(kept, id, Streaming(..streaming, dead_at: silent_at))
      }
      _ -> {
        events_wire.close(
          streaming.stream,
          "the subscription stopped streaming",
        )
        kept
      }
    }
  })
}

/// Whether a subscription needs the network this pass: it is due, or it is a
/// push subscription without a stream that nothing failed or held, which
/// opens again at once.
fn needs_network(
  sub: events_ledger.Subscription,
  held: Option(Connected),
  streams: Streams,
  now: Int,
) -> Bool {
  case dict.has_key(streams, sub.id), pushes(held, sub) {
    True, _ -> False
    False, True -> reopens(sub, now)
    False, False -> sub.next_at <= now
  }
}

/// Whether a push subscription without a stream opens one now: at once when
/// nothing failed or is held, when due while a batch waits for its filter,
/// and after its backoff and a jitter once it failed.
fn reopens(sub: events_ledger.Subscription, now: Int) -> Bool {
  case sub.failures, sub.pending {
    0, None -> True
    0, Some(_) -> sub.next_at <= now
    _, _ -> sub.next_at + jitter_ms(sub) <= now
  }
}

/// A wait of up to three seconds drawn from a failed subscription's random id
/// and failure count, so the streams a server restart broke, here and in
/// other clients, do not all come back in the same moment.
fn jitter_ms(sub: events_ledger.Subscription) -> Int {
  case digest.sha256(<<sub.id:utf8, sub.failures:32>>) {
    <<spread:16, _:bits>> -> spread % max_jitter_ms
    _ -> 0
  }
}

/// Whether the event types `held` last listed deliver `sub` by push.
fn pushes(held: Option(Connected), sub: events_ledger.Subscription) -> Bool {
  case held {
    Some(connection) -> delivery(connection, sub) == Ok(events_wire.Push)
    None -> False
  }
}

fn delivery(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(events_wire.Delivery, Nil) {
  list.find(connection.descriptors, fn(event) { event.name == sub.name })
  |> result.try(events_wire.delivery)
}

/// Serve the subscriptions that need the network, each saved against the
/// server `config` reads. Once connected, every push subscription without a
/// stream that can open again does, so a new connection takes all of them.
fn serve(
  context: Context,
  config: events_config.Config,
  subscriptions: List(events_ledger.Subscription),
  due: List(events_ledger.Subscription),
  held: Option(Connected),
  streams: Streams,
) -> #(Option(Connected), Streams) {
  let #(_, server) = context.pair
  let names = list.map(due, fn(sub) { sub.name })
  case
    leased(context.manager, fn() {
      connect(context, server.server, config, held, names)
    })
  {
    Error(Nil) -> #(held, streams)
    Ok(Error(failure)) -> {
      fail(context.host, due, failure)
      #(None, broken(context, streams))
    }
    Ok(Ok(connection)) ->
      serve_connected(context, subscriptions, held, streams, connection)
  }
}

/// Serve the subscriptions that need the network over `connection`, after
/// forgetting the streams of a connection it replaced.
fn serve_connected(
  context: Context,
  subscriptions: List(events_ledger.Subscription),
  held: Option(Connected),
  streams: Streams,
  connection: Connected,
) -> #(Option(Connected), Streams) {
  let streams = case same_connection(held, connection) {
    True -> streams
    False -> broken(context, streams)
  }
  let now = albedo_clock.system_ms()
  let wanted =
    list.filter(subscriptions, needs_network(_, Some(connection), streams, now))
  serve_each(context, connection, wanted, streams)
}

fn same_connection(held: Option(Connected), connection: Connected) -> Bool {
  case held {
    Some(before) ->
      endpoint.pid(before.endpoint) == endpoint.pid(connection.endpoint)
    None -> False
  }
}

/// Poll or open a stream for each subscription under its own lease, so a
/// pair with many due subscriptions or a slow server takes turns with the
/// other pairs. What a missing lease or a lost connection leaves unserved
/// stays due.
fn serve_each(
  context: Context,
  connection: Connected,
  subscriptions: List(events_ledger.Subscription),
  streams: Streams,
) -> #(Option(Connected), Streams) {
  case subscriptions {
    [] -> #(Some(connection), streams)
    [sub, ..later] ->
      case
        leased(context.manager, fn() { serve_one(context, connection, sub) })
      {
        Error(Nil) -> #(Some(connection), streams)
        Ok(#(None, _)) -> #(None, broken(context, streams))
        Ok(#(Some(connection), opened)) ->
          serve_each(
            context,
            connection,
            later,
            with_opened(streams, sub, opened),
          )
      }
  }
}

/// Open a stream for a subscription its event type delivers by push, or
/// poll it. Returns the connection to keep using, None once it had to close,
/// and the stream it opened.
fn serve_one(
  context: Context,
  connection: Connected,
  sub: events_ledger.Subscription,
) -> #(Option(Connected), Option(Streaming)) {
  let #(kept, outcome) = asked(connection, attempt(_, sub))
  #(kept, attended(context, sub, outcome))
}

/// `streams` with the stream `sub` opened, if it did.
fn with_opened(
  streams: Streams,
  sub: events_ledger.Subscription,
  opened: Option(Streaming),
) -> Streams {
  case opened {
    Some(streaming) -> dict.insert(streams, sub.id, streaming)
    None -> streams
  }
}

/// Serve a subscription whose stream the server ended because its event
/// type was removed or changed in place. As the extension asks, list the
/// event types again and subscribe against the current descriptor: a stream
/// from the saved cursor, a poll, or a pause for a type no longer offered.
/// A second such end before any occurrence pauses instead, so a server that
/// keeps ending it is not followed round.
fn rediscover(
  context: Context,
  held: Option(Connected),
  streams: Streams,
  streaming: Streaming,
  failure: client.Failure,
) -> #(Option(Connected), Streams) {
  let sub = streaming.sub
  case streaming.withdrawn, held {
    True, _ -> {
      fail(context.host, [sub], withdrawal(failure))
      #(held, streams)
    }
    False, None -> {
      fail(context.host, [sub], client.Lost("the MCP connection closed"))
      #(held, streams)
    }
    False, Some(connection) ->
      case
        leased(context.manager, fn() { resubscribe(context, connection, sub) })
      {
        Error(Nil) -> {
          let unleased = client.Lost("no network lease to list event types")
          fail(context.host, [sub], unleased)
          #(held, streams)
        }
        Ok(#(None, _)) -> #(None, broken(context, streams))
        Ok(#(Some(fresh), opened)) -> {
          let opened =
            option.map(opened, fn(streaming) {
              Streaming(..streaming, withdrawn: True)
            })
          #(Some(fresh), with_opened(streams, sub, opened))
        }
      }
  }
}

/// List the event types again, then open a stream for `sub` if its type
/// still offers push, or poll it otherwise. A refusal says the type was
/// withdrawn.
fn resubscribe(
  context: Context,
  connection: Connected,
  sub: events_ledger.Subscription,
) -> #(Option(Connected), Option(Streaming)) {
  case refresh(connection) {
    Error(failure) -> {
      fail(context.host, [sub], failure)
      #(None, None)
    }
    Ok(fresh) -> {
      let #(kept, outcome) = asked(fresh, attempt(_, sub))
      #(kept, attended(context, sub, result.map_error(outcome, withdrawal)))
    }
  }
}

/// A refusal of a subscription whose event type the server withdrew, saying
/// so. Other failures are kept as they are.
fn withdrawal(failure: client.Failure) -> client.Failure {
  case failure {
    client.Rejected(code, message) ->
      case list.contains([invalid_params, not_found, unsupported], code) {
        True ->
          client.Rejected(
            code,
            "the event type was removed or changed in place: " <> message,
          )
        False -> failure
      }
    _ -> failure
  }
}

/// Reuse the held connection when its configuration and process are current,
/// refreshing descriptors if the server changed them or one is missing.
fn connect(
  context: Context,
  server: String,
  config: events_config.Config,
  held: Option(Connected),
  names: List(String),
) -> Result(Connected, client.Failure) {
  case held {
    Some(connection) if connection.definition == config.connection ->
      case process.is_alive(endpoint.pid(connection.endpoint)) {
        True -> refresh_if_stale(connection, names)
        False -> open(context, server, config)
      }
    _ -> {
      close(held)
      open(context, server, config)
    }
  }
}

fn refresh_if_stale(
  connection: Connected,
  names: List(String),
) -> Result(Connected, client.Failure) {
  let changed = process.receive(connection.changed, 0) == Ok(Nil)
  let missing =
    list.any(names, fn(name) {
      !list.any(connection.descriptors, fn(event) { event.name == name })
    })
  case changed || missing {
    True -> refresh(connection)
    False -> Ok(connection)
  }
}

fn open(
  context: Context,
  server: String,
  config: events_config.Config,
) -> Result(Connected, client.Failure) {
  let session = identity.of(context.host.storage, context.pair.0)
  use opened <- result.try(events_config.open(server, config, session))
  let changed = process.new_subject()
  arm_changes(opened, changed)
  case events_wire.list(opened.client, opened.call_timeout) {
    Ok(descriptors) ->
      Ok(Connected(config.connection, opened, descriptors, changed))
    Error(failure) -> {
      endpoint.close(opened)
      Error(failure)
    }
  }
}

fn arm_changes(opened: endpoint.Endpoint, changed: Subject(Nil)) -> Nil {
  client.on_events_change(opened.client, fn() { process.send(changed, Nil) })
}

/// Lists the descriptors again. A failure closes the connection.
fn refresh(connection: Connected) -> Result(Connected, client.Failure) {
  let opened = connection.endpoint
  arm_changes(opened, connection.changed)
  case events_wire.list(opened.client, opened.call_timeout) {
    Ok(descriptors) -> Ok(Connected(..connection, descriptors: descriptors))
    Error(failure) -> {
      endpoint.close(opened)
      Error(failure)
    }
  }
}

/// Ask for `sub` in the mode the event types `connection` lists give it: a
/// stream when its type offers push, else a poll. `asked` calls this again
/// after listing them again, so the retry follows the new listing.
fn attempt(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(Attempt, client.Failure) {
  case delivery(connection, sub) {
    Ok(events_wire.Push) -> open_stream(connection, sub) |> result.map(Opened)
    _ -> request(connection, sub) |> result.map(Polled)
  }
}

/// Record what an attempt got: settle a polled batch or a refusal, or start
/// the stream it opened, which is returned.
fn attended(
  context: Context,
  sub: events_ledger.Subscription,
  outcome: Result(Attempt, client.Failure),
) -> Option(Streaming) {
  case outcome {
    Ok(Opened(#(stream, batch))) -> started(context, sub, stream, batch)
    Ok(Polled(batch)) -> {
      settle(context, sub, Ok(batch))
      None
    }
    Error(failure) -> {
      settle(context, sub, Error(failure))
      None
    }
  }
}

/// Ask `ask` of the connection. When the answer says the listed event types
/// are out of date, list them again and ask once more. Returns the
/// connection to keep using, None once it had to close, and the answer.
fn asked(
  connection: Connected,
  ask: fn(Connected) -> Result(a, client.Failure),
) -> #(Option(Connected), Result(a, client.Failure)) {
  let outcome = ask(connection)
  case relists(outcome) {
    False -> #(Some(connection), outcome)
    True ->
      case refresh(connection) {
        Ok(fresh) -> #(Some(fresh), ask(fresh))
        Error(_) -> #(None, outcome)
      }
  }
}

/// Whether an answer says the listed event types are out of date: the
/// mirrored headers changed (HeaderMismatch), or the event type was removed
/// (NotFound) or changed in place (Unsupported), which the extension answers
/// with rediscovery.
fn relists(outcome: Result(a, client.Failure)) -> Bool {
  case outcome {
    Error(client.Rejected(code, _)) ->
      list.contains([header_mismatch, not_found, unsupported], code)
    _ -> False
  }
}

fn request(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(events_wire.Batch, client.Failure) {
  use #(descriptor, arguments) <- result.try(subscribed(connection, sub))
  events_wire.poll(
    connection.endpoint.client,
    descriptor,
    arguments,
    sub.cursor,
    sub.max_age_ms,
    connection.endpoint.call_timeout,
  )
}

fn open_stream(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(#(events_wire.Stream, events_wire.Batch), client.Failure) {
  use #(descriptor, arguments) <- result.try(subscribed(connection, sub))
  events_wire.stream(
    connection.endpoint.client,
    descriptor,
    arguments,
    sub.cursor,
    sub.max_age_ms,
    connection.endpoint.call_timeout,
  )
}

/// The event type a subscription names, as last listed, and its saved
/// arguments.
fn subscribed(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(#(events_wire.Descriptor, Dynamic), client.Failure) {
  use descriptor <- result.try(
    list.find(connection.descriptors, fn(event) { event.name == sub.name })
    |> result.replace_error(client.Rejected(
      -32_023,
      "event type is no longer offered",
    )),
  )
  use arguments <- result.try(
    json_arguments(sub.arguments)
    |> result.replace_error(client.Invalid(
      "saved subscription arguments are invalid",
    )),
  )
  Ok(#(descriptor, arguments))
}

/// Settle the confirmation a stream opened with, which saves its position;
/// a stream that cannot keep it closes again.
fn started(
  context: Context,
  sub: events_ledger.Subscription,
  stream: events_wire.Stream,
  batch: events_wire.Batch,
) -> Option(Streaming) {
  let streaming = Streaming(stream, sub, dead_at(stream), False)
  case settled(context, streaming, batch) {
    Ok(streaming) -> Some(streaming)
    Error(Nil) -> {
      events_wire.close(stream, "its position could not be saved")
      None
    }
  }
}

/// Settle what a stream sent, with what else it has queued up to one poll's
/// worth of occurrences, through the path a polled batch takes. The stream
/// stays open while each batch commits as a poll's would or waits for the
/// subscription's filter; otherwise it closes, to open again from the saved
/// cursor. Once the server ended it, it fails the subscription as a lost
/// connection or a refused poll would, unless the server withdrew its event
/// type.
fn delivered(
  context: Context,
  streaming: Streaming,
  message: client.Streamed,
) -> Delivered {
  let first = events_wire.take(streaming.stream, message)
  // At most as many notices as a stream may leave unread, so one that sends
  // as fast as it is read still commits.
  let left = events_wire.stream_intake.notices - 1
  let notices = queued(streaming.stream, [first], count(first), left)
  let gathered = events_wire.gather(streaming.stream.heartbeat_ms, notices)
  let stream =
    events_wire.Stream(..streaming.stream, heartbeat_ms: gathered.heartbeat_ms)
  let occurred = list.any(notices, fn(notice) { count(notice) > 0 })
  let streaming =
    Streaming(
      ..streaming,
      stream:,
      dead_at: dead_at(stream),
      withdrawn: streaming.withdrawn && !occurred,
    )
  let kept = case gathered.batch, gathered.over {
    Some(batch), _ -> settled(context, streaming, batch)
    None, None -> alive(context, streaming)
    None, Some(_) -> Ok(streaming)
  }
  case kept, gathered.over {
    Ok(streaming), None -> Open(streaming)
    Ok(streaming), Some(end) -> {
      events_wire.close(streaming.stream, "the stream ended")
      case withdraws(end) {
        Ok(failure) -> Withdrawn(streaming, failure)
        Error(Nil) -> {
          fail(context.host, [streaming.sub], ended(end))
          lost(context, streaming)
          Shut
        }
      }
    }
    Error(Nil), _ -> {
      events_wire.close(streaming.stream, "its position could not be saved")
      lost(context, streaming)
      Shut
    }
  }
}

/// The server's error when it ended a stream because the event type was
/// removed (NotFound) or changed in place (Unsupported).
fn withdraws(end: Result(Nil, client.Failure)) -> Result(client.Failure, Nil) {
  case end {
    Error(client.Rejected(code, _) as failure) ->
      case code == not_found || code == unsupported {
        True -> Ok(failure)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Why a stream that ended stops delivering: the server's error, or a close
/// with its result, which leaves the subscription to open again after the
/// backoff.
fn ended(end: Result(Nil, client.Failure)) -> client.Failure {
  case end {
    Ok(Nil) -> client.Lost("the MCP server closed the event stream")
    Error(failure) -> failure
  }
}

/// `notices`, newest first, and what the stream queued behind them, oldest
/// first: up to as many occurrences as one poll may return, `left` more
/// notices, or the notice that ends it.
fn queued(
  stream: events_wire.Stream,
  notices: List(events_wire.Notice),
  occurrences: Int,
  left: Int,
) -> List(events_wire.Notice) {
  case notices {
    [events_wire.Over(_), ..] -> list.reverse(notices)
    _ if occurrences >= events_wire.max_events || left <= 0 ->
      list.reverse(notices)
    _ ->
      case events_wire.receive(stream, 0) {
        Ok(message) -> {
          let notice = events_wire.take(stream, message)
          let occurrences = occurrences + count(notice)
          queued(stream, [notice, ..notices], occurrences, left - 1)
        }
        Error(Nil) -> list.reverse(notices)
      }
  }
}

fn count(notice: events_wire.Notice) -> Int {
  case notice {
    events_wire.Occurred(..) -> 1
    _ -> 0
  }
}

/// Settle one batch a stream delivered, and read the subscription back.
/// Error when the ledger did not take it as a poll's batch: it failed, or
/// paused.
fn settled(
  context: Context,
  streaming: Streaming,
  batch: events_wire.Batch,
) -> Result(Streaming, Nil) {
  let sub = streaming.sub
  case settle(context, sub, Ok(batch)) {
    False -> Error(Nil)
    True ->
      case events_ledger.get(context.host.storage, sub.session, sub.id) {
        Ok(Some(row)) -> Ok(Streaming(..streaming, sub: row))
        _ -> Error(Nil)
      }
  }
}

/// Refresh the durable due time for a stream message with no event position.
fn alive(context: Context, streaming: Streaming) -> Result(Streaming, Nil) {
  case
    events_ledger.keep_alive(
      context.host.storage,
      streaming.sub,
      albedo_clock.system_ms()
        + events_wire.quiet_ms(streaming.stream.heartbeat_ms),
    )
  {
    Ok(row) -> Ok(Streaming(..streaming, sub: row))
    Error(_) -> Error(Nil)
  }
}

/// Whether a stream's subscription holds a batch its filter has not decided.
/// The stream stays open but unread until the decision commits, so what the
/// server sends meanwhile waits within the client's intake bounds, and a
/// stream that outruns them breaks as any other does.
fn undecided(streaming: Streaming) -> Bool {
  option.is_some(streaming.sub.pending)
}

/// When a stream counts as dead if it sends nothing more.
fn dead_at(stream: events_wire.Stream) -> Int {
  albedo_clock.monotonic_ms()
  + albedo_clock.delay_ms(events_wire.quiet_ms(stream.heartbeat_ms))
}

/// Close the streams silent for three heartbeat intervals, other than those
/// left unread while a filter decides. Each fails as a lost connection
/// would, and opens again after the backoff.
fn lapse(context: Context, streams: Streams) -> Streams {
  let now = albedo_clock.monotonic_ms()
  dict.fold(streams, dict.new(), fn(kept, id, streaming) {
    case streaming.dead_at > now || undecided(streaming) {
      True -> dict.insert(kept, id, streaming)
      False -> {
        events_wire.close(
          streaming.stream,
          "it sent nothing for three heartbeats",
        )
        let silent = client.Lost("the event stream went silent")
        fail(context.host, [streaming.sub], silent)
        lost(context, streaming)
        kept
      }
    }
  })
}

/// Flag a gap on the subscription of a stream that broke when its event type
/// has no replay, which its null saved cursor shows: what the server sends
/// before the stream opens again is gone, so the next letter warns of it. A
/// type with replay opens again from its saved cursor and misses nothing.
fn lost(context: Context, streaming: Streaming) -> Nil {
  case streaming.sub.cursor {
    Some(_) -> Nil
    None -> {
      let _flagged = events_ledger.mark_gap(context.host.storage, streaming.sub)
      Nil
    }
  }
}

/// Forget the streams of a connection that broke, flagging a gap on each
/// that cannot replay what it missed.
fn broken(context: Context, streams: Streams) -> Streams {
  dict.each(streams, fn(_, streaming) { lost(context, streaming) })
  dropped(streams)
}

/// Accept a polled batch only if the session is still polled; the poll may
/// have outlived a close or a disabled extension.
fn settle(
  context: Context,
  sub: events_ledger.Subscription,
  outcome: Result(events_wire.Batch, client.Failure),
) -> Bool {
  let host = context.host
  case outcome {
    Error(failure) -> {
      fail(host, [sub], failure)
      False
    }
    Ok(batch) ->
      case context.seams.standing(sub.session, sub.source) {
        Suspended | Ended -> False
        Polling ->
          case
            events_ledger.accept(
              host.storage,
              host.inbox,
              host.deliverable,
              sub,
              batch,
            )
          {
            Ok(events_ledger.Handled) -> True
            Ok(events_ledger.Skipped) -> False
            Ok(events_ledger.Dispatch(payload)) -> {
              dispatch(context, sub, payload)
              True
            }
            Error(reason) -> {
              fail(host, [sub], client.Lost(reason))
              False
            }
          }
      }
  }
}

/// Hand a filtered subscription's batch to the session's kernel, which runs
/// the filter and answers with `decide` through its own routes.
///
/// The post first asks the session to attach a kernel, booting one when it
/// keeps none, so an idle or restarted session still runs its filter. Only the
/// kernel itself can report its filter lost: it answers `mcp_events.filter_lost`
/// when it has no filter and no saved source to rebuild one from, which pauses
/// the subscription. Failing to get a kernel at all (a boot error, a session
/// that is ending, an unreachable actor) is transient, so the held batch
/// retries through the ledger's ordinary backoff instead of pausing.
fn dispatch(
  context: Context,
  sub: events_ledger.Subscription,
  payload: json.Json,
) -> Nil {
  let host = context.host
  case context.seams.post(sub.session, "mcp_event_batch", payload) {
    Ok(Nil) -> Nil
    Error(reason) -> {
      let _retried =
        events_ledger.retry(
          host.storage,
          sub,
          "the kernel could not take the batch: " <> reason,
        )
      Nil
    }
  }
}

fn fail(
  host: Host,
  subscriptions: List(events_ledger.Subscription),
  failure: client.Failure,
) -> Nil {
  list.each(subscriptions, fn(sub) {
    let _recorded = events_ledger.fail(host.storage, host.inbox, sub, failure)
    Nil
  })
}

fn json_arguments(text: String) -> Result(Dynamic, json.DecodeError) {
  json.parse(text, decode.dynamic)
}

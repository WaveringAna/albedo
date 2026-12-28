//// Daemon-owned Claude Code channel listeners. A session subscribes to a
//// configured server whose saved settings turn `channel` on, or to a server
//// its editor supplies whose name the settings list in `editorChannels`
//// (`channels_ledger`), and one linked worker per stored (session, server)
//// pair holds that pair's own persistent client and posts each event the
//// server pushes into the session's inbox, so an event wakes an idle session.
//// While the editor supplies no server of that name, the pair has no worker
//// and reports why.
////
//// The manager rereads the stored pairs once a tick, and the channel
//// settings while any pair is stored. It starts a worker for a new pair,
//// tells a running one when its server definition or the quiet window
//// changed, and stops the pairs that unsubscribed, whose server no longer
//// offers a channel, or whose session stopped taking MCP events. A worker
//// closes its connection when the manager tells it Stop, and ends with the
//// manager it is linked to, after which the client's owner death closes the
//// connection. A restarted manager therefore never leaves a listener behind.
////
//// A worker reports where its listener stands through the manager, which
//// records only what the pair's current worker says: one it told to stop
//// cannot overwrite what the manager reported since. A pair gets no new
//// worker until the one told to stop is down.
////
//// Notifications carry no id and are never acknowledged, so nothing dedupes
//// or replays them: one pushed while no listener is connected is lost.

import albedo_clock
import albedo_env/log
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/channels/channels_config.{type Config, type Server}
import albedo_ext_mcp/channels/channels_ledger.{type Deliverable}
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/leases.{type Leases}
import albedo_ext_mcp/protocol/channels_wire
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/identity
import albedo_ext_mcp/servers/origin.{type Origin, type Source}
import albedo_process
import albedo_sdk/input
import albedo_sdk/network_context
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

/// How often the manager rereads the stored pairs.
const tick_ms = 2000

const startup_timeout_ms = 5000

/// How long a worker waits in the lease queue before leaving its open due.
const claim_timeout_ms = 60_000

/// Most opens allowed at once, across every worker.
const max_network_leases = 8

/// How long a worker waits before its first retry of a server that did not
/// open, and the longest it waits.
const retry_first_ms = 1000

const retry_limit_ms = 60_000

/// How often a listening worker reports that it is. A session that
/// unsubscribes and subscribes again stores a new row, which the worker
/// never hears of.
const report_ms = 30_000

/// Whether a session still takes channel events.
pub type Standing {
  /// The session selects MCP, is not moving, and is not a closed child or
  /// peer.
  Listening
  /// Not listened to now: MCP is turned off for it, or it is moving.
  Suspended
  /// Closed for good, so its subscriptions are removed.
  Ended
}

/// A (session, server) pair; each has at most one worker.
pub type Pair =
  #(String, Origin)

/// One open connection, as its worker holds it.
pub type Opened {
  Opened(
    /// The client's process, which the worker monitors.
    pid: Pid,
    /// Registers the callback each pushed event reaches.
    listen: fn(fn(channels_wire.Event) -> Nil) -> Nil,
    /// Closes the connection within a bounded wait.
    close: fn() -> Nil,
  )
}

/// Why a server gave its worker no connection to listen on.
pub type Refusal {
  /// It did not open, and is tried again after a backoff.
  Unreachable(reason: String)
  /// It opened but offers no channel, and is not tried again until its
  /// configuration changes.
  Unusable(reason: String)
}

/// The reads and effects a manager uses, so a test can place each one.
/// `seams` builds production's.
pub type Seams {
  Seams(
    /// The channel settings, read once a tick while any pair is stored.
    config: fn() -> Result(Config, String),
    /// The stored subscriptions, read once a tick.
    pairs: fn() -> Result(List(Pair), String),
    /// A session's standing for the subscriptions to servers from a source.
    standing: fn(String, Source) -> Standing,
    /// The server a session's editor supplies under a name, read each tick
    /// for each of its pairs that `editorChannels` names.
    supplied: fn(String, String) -> Result(Server, events_config.Missing),
    /// Removes the subscriptions of a session that ended.
    end_session: fn(String) -> Nil,
    /// Opens one server's client for the calling worker, which owns it.
    open: fn(String, Server) -> Result(Opened, Refusal),
    /// Posts one rendered event to the pair's session with the quiet window;
    /// Ok(False) when the session no longer takes it.
    post: fn(Pair, String, Int) -> Result(Bool, String),
    /// Records where a pair's listener stands.
    report: fn(Pair, channels_ledger.Status, Option(String)) -> Nil,
  )
}

/// Production's seams over the extension's store and the daemon's inbox.
pub fn seams(
  scope: storage.Storage,
  inbox: input.Inbox,
  deliverable: Deliverable,
  standing: fn(String, Source) -> Standing,
  editor: events_config.Editor,
) -> Seams {
  Seams(
    config: channels_config.read,
    pairs: fn() { channels_ledger.pairs(scope) },
    standing:,
    supplied: fn(session, server) {
      channels_config.editor(session, server, editor)
    },
    end_session: fn(session) {
      let _removed = channels_ledger.end_session(scope, session)
      Nil
    },
    open: fn(session, server) { open(scope, session, server) },
    post: fn(pair, body, debounce_ms) {
      channels_ledger.post(
        scope,
        inbox,
        deliverable,
        pair.0,
        pair.1,
        body,
        debounce_ms,
      )
    },
    report: fn(pair, status, detail) {
      let _reported =
        channels_ledger.report(scope, pair.0, pair.1, status, detail)
      Nil
    },
  )
}

/// Opens `server`'s client with the calling worker as its owner, when the
/// server offers a channel it can push on.
fn open(
  scope: storage.Storage,
  session: String,
  server: Server,
) -> Result(Opened, Refusal) {
  use opened <- result.try(
    endpoint.open(
      server.name,
      server.definition,
      server.secret,
      endpoint.Owner(process.self()),
      identity.of(scope, session),
    )
    |> result.map_error(fn(refusal) {
      case refusal {
        endpoint.Unavailable(failure) -> Unreachable(failure.reason)
        endpoint.SignIn(reason) ->
          Unreachable("the MCP server requires a sign-in: " <> reason)
      }
    }),
  )
  let http = catalogue.is_http(server.definition)
  let unusable = case client.channel(opened.client) {
    False -> Some("the server declared no claude/channel capability")
    // A 2026-07-28 HTTP server streams only the list changes a client
    // subscribes to, so it has nowhere to push a channel event.
    True if http ->
      case client.modern(opened.client) {
        True -> Some("a 2026-07-28 HTTP server has no stream for its channel")
        False -> None
      }
    True -> None
  }
  case unusable {
    Some(reason) -> {
      endpoint.close(opened)
      Error(Unusable(reason))
    }
    None ->
      Ok(
        Opened(
          pid: endpoint.pid(opened),
          listen: client.on_channel(opened.client, _),
          close: fn() { endpoint.close(opened) },
        ),
      )
  }
}

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
  /// Where `worker`'s listener for `pair` stands now.
  Reported(
    worker: Pid,
    pair: Pair,
    status: channels_ledger.Status,
    detail: Option(String),
  )
  /// A linked worker (or linked parent) exited.
  WorkerExited(process.ExitMessage)
}

/// What the manager tells a worker.
type Command {
  /// Keep listening with this server and quiet window.
  Keep(server: Server, debounce_ms: Int)
  Stop
}

/// What a worker was last told, so an unchanged pair is left alone.
type Sent {
  Sent(fingerprint: String, debounce_ms: Int)
}

type Worker {
  Worker(pid: Pid, tell: Subject(Command), sent: Sent)
}

type State {
  State(
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Pair, Worker),
    /// The opens its workers run under.
    leases: Leases,
    /// The servers that turn their channel on but cannot be opened as saved,
    /// as last logged, so each change is logged once.
    refused: List(#(String, String)),
    /// The stored pairs that are not listened to, with why, as last
    /// reported.
    unoffered: Dict(Pair, String),
    /// The workers told to stop that are not yet down.
    stopping: Dict(Pair, Pid),
    /// Per-pair crash count and earliest monotonic retry time after an
    /// abnormal worker exit, preventing tight respawn loops.
    crash_backoff: Dict(Pair, #(Int, Int)),
    /// Spawns a worker linked to the manager.
    spawn: fn(fn() -> Nil) -> Pid,
  )
}

/// What a worker's loop keeps.
type Context {
  Context(
    seams: Seams,
    manager: Subject(Message),
    pair: Pair,
    /// What the manager says next.
    wake: Subject(Command),
    /// Each event the connection pushes. The client's callback only sends
    /// here, so the client's own loop never waits on a storage write.
    pushed: Subject(channels_wire.Event),
  )
}

/// A worker's connection: the client process it monitors, and how to close
/// it.
type Connected {
  Connected(fingerprint: String, monitor: process.Monitor, close: fn() -> Nil)
}

/// Where a worker is.
type Held {
  /// No connection, and the next attempt is due at `retry_at`.
  Waiting(failures: Int, retry_at: Int)
  /// The server offers no channel as it is configured, so it is not asked
  /// again until its fingerprint changes.
  Unarmed(fingerprint: String)
  /// The connection is open, with the callback registered.
  Armed(Connected)
}

/// What a wait ended with.
type Wait {
  Told(Command)
  Pushed(channels_wire.Event)
  /// The connection's client process ended.
  Lost
  /// The wait ran out.
  Idle
}

pub fn start(seams: Seams) -> Result(actor.Started(Nil), actor.StartError) {
  start_spawning(seams, network_context.spawn)
}

/// `start`, with each worker spawned by `spawn`, so a test can hold one back.
pub fn start_spawning(
  seams: Seams,
  spawn: fn(fn() -> Nil) -> Pid,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.trap_exits(True)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(WorkerExited)
    process.send(self, Tick)
    Ok(
      actor.initialised(State(
        seams,
        self,
        dict.new(),
        leases.new(max_network_leases),
        [],
        dict.new(),
        dict.new(),
        dict.new(),
        spawn,
      ))
      |> actor.selecting(selector)
      |> actor.returning(Nil),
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
    Reported(worker, pair, status, detail) -> {
      case dict.get(state.workers, pair) {
        Ok(held) if held.pid == worker ->
          state.seams.report(pair, status, detail)
        _ -> Nil
      }
      actor.continue(state)
    }
    WorkerExited(exit) -> worker_exited(state, exit)
    Tick -> {
      let workers =
        dict.filter(state.workers, fn(_, worker) {
          process.is_alive(worker.pid)
        })
      let stopping =
        dict.filter(state.stopping, fn(_, pid) { process.is_alive(pid) })
      let state = reconcile(State(..state, workers:, stopping:))
      let _timer = albedo_clock.send_after(state.self, tick_ms, Tick)
      actor.continue(State(..state, leases: leases.sweep(state.leases)))
    }
  }
}

/// Isolate abnormal worker exits so one failing pair logs, reports
/// unavailable, and backs off without killing sibling workers or the manager.
fn worker_exited(
  state: State,
  exit: process.ExitMessage,
) -> actor.Next(State, Message) {
  let active =
    dict.to_list(state.workers)
    |> list.find(fn(entry) { { entry.1 }.pid == exit.pid })
  let stopping =
    dict.to_list(state.stopping)
    |> list.find(fn(entry) { entry.1 == exit.pid })
  case active, stopping, exit.reason {
    Ok(#(pair, _)), _, process.Normal ->
      actor.continue(
        State(
          ..state,
          workers: dict.delete(state.workers, pair),
          crash_backoff: dict.delete(state.crash_backoff, pair),
        ),
      )
    Ok(#(pair, _)), _, reason -> {
      log.error(
        "MCP channel worker for "
        <> { pair.1 }.server
        <> " crashed: "
        <> endpoint.exit_summary(reason),
      )
      state.seams.report(
        pair,
        channels_ledger.Unavailable,
        Some("the channel listener crashed unexpectedly"),
      )
      let crashes = case dict.get(state.crash_backoff, pair) {
        Ok(#(previous, _)) -> previous + 1
        Error(Nil) -> 1
      }
      let retry_at =
        now() + albedo_clock.delay_ms(endpoint.crash_backoff_ms(crashes))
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
    _, Ok(#(pair, _)), _ ->
      actor.continue(
        State(..state, stopping: dict.delete(state.stopping, pair)),
      )
    Error(Nil), Error(Nil), process.Normal -> actor.continue(state)
    Error(Nil), Error(Nil), _ -> actor.stop()
  }
}

/// Start and stop workers for the pairs the subscriptions and settings ask
/// for. A failed read changes nothing: live listeners stay up rather than
/// being stopped on a guess.
fn reconcile(state: State) -> State {
  case state.seams.pairs(), dict.is_empty(state.workers) {
    Error(_), _ -> state
    // Nothing is subscribed and nothing listens, so the settings are not
    // read at all. What was reported goes, so a pair subscribed again says
    // again why it is not listened to.
    Ok([]), True ->
      State(..state, unoffered: dict.new(), crash_backoff: dict.new())
    Ok(pairs), _ ->
      case state.seams.config() {
        Error(_) -> state
        Ok(config) -> {
          let refused = logged(state.refused, config.refused)
          let #(wanted, unoffered) = wanted(state.seams, config, pairs)
          report_unoffered(state, unoffered)
          let crash_backoff =
            dict.filter(state.crash_backoff, fn(pair, _) {
              dict.has_key(wanted, pair)
            })
          let #(workers, stopping) =
            apply(State(..state, crash_backoff:), wanted)
          State(
            ..state,
            workers:,
            refused:,
            unoffered:,
            stopping:,
            crash_backoff:,
          )
        }
      }
  }
}

/// Report each pair that is not listened to, once per change of why.
fn report_unoffered(state: State, unoffered: Dict(Pair, String)) -> Nil {
  use pair, detail <- dict.each(unoffered)
  case dict.get(state.unoffered, pair) == Ok(detail) {
    True -> Nil
    False -> state.seams.report(pair, channels_ledger.Unavailable, Some(detail))
  }
}

/// Log the servers that turn their channel on but cannot be opened as saved,
/// once per change rather than once per tick.
fn logged(
  before: List(#(String, String)),
  refused: List(#(String, String)),
) -> List(#(String, String)) {
  case before == refused {
    True -> Nil
    False ->
      list.each(refused, fn(note) {
        log.warning("MCP channel server " <> note.0 <> ": " <> note.1)
      })
  }
  refused
}

/// The pairs to listen on, with what each worker needs, and the pairs of
/// listening sessions that are not listened to, with why. A session that
/// ended has its subscriptions removed; a suspended one is asked again next
/// tick.
fn wanted(
  seams: Seams,
  config: Config,
  pairs: List(Pair),
) -> #(Dict(Pair, #(Server, Int)), Dict(Pair, String)) {
  let standings =
    list.map(pairs, fn(pair) { #(pair.0, origin.source(pair.1)) })
    |> list.unique
    |> list.map(fn(key) { #(key, seams.standing(key.0, key.1)) })
    |> dict.from_list
  dict.each(standings, fn(key, standing) {
    case standing {
      Ended -> seams.end_session(key.0)
      Listening | Suspended -> Nil
    }
  })
  list.fold(pairs, #(dict.new(), dict.new()), fn(found, pair) {
    case dict.get(standings, #(pair.0, origin.source(pair.1))) {
      Ok(Listening) ->
        case offered(seams, config, pair.1) {
          Ok(server) -> #(
            dict.insert(found.0, pair, #(server, config.debounce_ms)),
            found.1,
          )
          Error(detail) -> #(found.0, dict.insert(found.1, pair, detail))
        }
      _ -> found
    }
  })
}

/// The channel server `server` names now, or why it is not listened to.
fn offered(
  seams: Seams,
  config: Config,
  server: Origin,
) -> Result(Server, String) {
  case server {
    origin.ConfiguredServer(name) ->
      list.find(config.servers, fn(server) { server.name == name })
      |> result.replace_error("the server is not configured as a channel")
    origin.EditorServer(name, session) -> {
      use <- bool.guard(
        !list.contains(config.editor_channels, name),
        Error(channels_config.unlisted(name)),
      )
      seams.supplied(session, name)
      |> result.map_error(events_config.missing_text)
    }
  }
}

/// The workers to keep and the ones told to stop. A wanted pair whose
/// stopped worker is still up waits for a later tick.
fn apply(
  state: State,
  wanted: Dict(Pair, #(Server, Int)),
) -> #(Dict(Pair, Worker), Dict(Pair, Pid)) {
  let #(kept, stopping) =
    dict.fold(
      state.workers,
      #(dict.new(), state.stopping),
      fn(found, pair, worker) {
        let #(kept, stopping) = found
        case dict.get(wanted, pair) {
          Error(Nil) -> {
            process.send(worker.tell, Stop)
            #(kept, dict.insert(stopping, pair, worker.pid))
          }
          Ok(#(server, debounce_ms)) -> {
            let sent = Sent(server.fingerprint, debounce_ms)
            case sent == worker.sent {
              True -> Nil
              False -> process.send(worker.tell, Keep(server, debounce_ms))
            }
            #(dict.insert(kept, pair, Worker(..worker, sent:)), stopping)
          }
        }
      },
    )
  let current = now()
  let workers =
    dict.fold(wanted, kept, fn(workers, pair, want) {
      let backed_off = case dict.get(state.crash_backoff, pair) {
        Ok(#(_, retry_at)) -> retry_at > current
        Error(Nil) -> False
      }
      case
        dict.has_key(workers, pair)
        || dict.has_key(stopping, pair)
        || backed_off
      {
        True -> workers
        False ->
          case spawn_worker(state, pair, want) {
            Ok(worker) -> dict.insert(workers, pair, worker)
            Error(Nil) -> workers
          }
      }
    })
  #(workers, stopping)
}

fn spawn_worker(
  state: State,
  pair: Pair,
  want: #(Server, Int),
) -> Result(Worker, Nil) {
  let #(server, debounce_ms) = want
  let State(seams:, self: manager, spawn:, ..) = state
  // Linked: a manager that is killed takes its workers with it.
  use #(pid, wake) <- result.map(
    albedo_process.start_linked_worker(spawn, startup_timeout_ms, fn(wake) {
      let context = Context(seams, manager, pair, wake, process.new_subject())
      step(context, server, debounce_ms, Waiting(0, now()))
    }),
  )
  Worker(pid, wake, Sent(server.fingerprint, debounce_ms))
}

/// Keep this pair's listener until the manager stops it: open the server,
/// register the callback, and wait for what the manager or the connection
/// says next.
fn step(context: Context, server: Server, debounce_ms: Int, held: Held) -> Nil {
  case held {
    Waiting(failures, retry_at) ->
      step_waiting(context, server, debounce_ms, held, failures, retry_at)
    Unarmed(fingerprint) ->
      step_unarmed(context, server, debounce_ms, held, fingerprint)
    Armed(connection) ->
      step_armed(context, server, debounce_ms, held, connection)
  }
}

fn step_waiting(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  failures: Int,
  retry_at: Int,
) -> Nil {
  case await(context, None, Some(int.max(0, retry_at - now()))) {
    Told(Stop) -> Nil
    Told(Keep(next, ms)) -> step(context, next, ms, open_held(context, next, 0))
    // An event a connection that ended had queued: nothing replays it.
    Pushed(_) -> step(context, server, debounce_ms, held)
    Lost | Idle ->
      step(context, server, debounce_ms, open_held(context, server, failures))
  }
}

fn step_unarmed(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  fingerprint: String,
) -> Nil {
  case await(context, None, None) {
    Told(Stop) -> Nil
    Told(Keep(next, ms)) if next.fingerprint == fingerprint ->
      step(context, next, ms, held)
    Told(Keep(next, ms)) -> step(context, next, ms, open_held(context, next, 0))
    Pushed(_) | Lost | Idle -> step(context, server, debounce_ms, held)
  }
}

fn step_armed(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  connection: Connected,
) -> Nil {
  case
    await(context, Some(connection), Some(albedo_clock.delay_ms(report_ms)))
  {
    Told(Stop) -> connection.close()
    // A changed quiet window needs no new connection; a changed
    // definition does.
    Told(Keep(next, ms)) if next.fingerprint == connection.fingerprint ->
      step(context, next, ms, held)
    Told(Keep(next, ms)) -> {
      connection.close()
      step(context, next, ms, open_held(context, next, 0))
    }
    Pushed(event) -> {
      deliver(context, server.name, debounce_ms, event)
      step(context, server, debounce_ms, held)
    }
    // Opened again after one backoff step, so a server that keeps
    // dropping its connection cannot spin the worker.
    Lost -> {
      let reason = "the connection to the server ended"
      report(context, channels_ledger.Connecting, Some(reason))
      step(context, server, debounce_ms, retrying(1))
    }
    Idle -> {
      report(context, channels_ledger.Listening, None)
      step(context, server, debounce_ms, held)
    }
  }
}

/// Open `server`'s client under a lease and register the callback, and
/// report where the listener stands now.
fn open_held(context: Context, server: Server, failures: Int) -> Held {
  let opened =
    leases.hold(context.manager, Claim, Release, claim_timeout_ms, fn() {
      context.seams.open(context.pair.0, server)
    })
  case opened {
    // No lease came in time, so nothing was opened.
    Error(Nil) -> retrying(failures + 1)
    Ok(Error(Unreachable(reason))) -> {
      report(context, channels_ledger.Connecting, Some(reason))
      retrying(failures + 1)
    }
    Ok(Error(Unusable(reason))) -> {
      report(context, channels_ledger.Unavailable, Some(reason))
      Unarmed(server.fingerprint)
    }
    Ok(Ok(opened)) -> {
      opened.listen(process.send(context.pushed, _))
      report(context, channels_ledger.Listening, None)
      Armed(Connected(
        server.fingerprint,
        process.monitor(opened.pid),
        opened.close,
      ))
    }
  }
}

/// Tell the manager where this worker's listener stands.
fn report(
  context: Context,
  status: channels_ledger.Status,
  detail: Option(String),
) -> Nil {
  process.send(
    context.manager,
    Reported(process.self(), context.pair, status, detail),
  )
}

/// Post one pushed event into the pair's session. One the session no longer
/// takes is dropped; one its inbox has no room for is dropped and logged.
fn deliver(
  context: Context,
  server: String,
  debounce_ms: Int,
  event: channels_wire.Event,
) -> Nil {
  let body = channels_wire.render(server, event)
  case context.seams.post(context.pair, body, debounce_ms) {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning(
        "MCP channel event from " <> server <> " was not posted: " <> reason,
      )
  }
}

/// Wait for the manager's next word, a pushed event, or the connection's
/// end, for at most `timeout` milliseconds when one is given.
fn await(
  context: Context,
  connection: Option(Connected),
  timeout: Option(Int),
) -> Wait {
  let selector =
    process.new_selector()
    |> process.select_map(context.wake, Told)
    |> process.select_map(context.pushed, Pushed)
  let selector = case connection {
    Some(connection) ->
      process.select_specific_monitor(selector, connection.monitor, fn(_) {
        Lost
      })
    None -> selector
  }
  case timeout {
    Some(ms) -> process.selector_receive(selector, ms) |> result.unwrap(Idle)
    None -> process.selector_receive_forever(selector)
  }
}

/// The monotonic clock can be negative, so "now" is read, never written as
/// zero.
fn now() -> Int {
  albedo_clock.monotonic_ms()
}

/// Waiting for the next open: one second after the first failure, then
/// doubling, up to a minute.
fn retrying(failures: Int) -> Held {
  let doublings = int.clamp(failures - 1, 0, 6)
  let delay =
    int.min(
      retry_first_ms * int.bitwise_shift_left(1, doublings),
      retry_limit_ms,
    )
  Waiting(failures, now() + albedo_clock.delay_ms(delay))
}

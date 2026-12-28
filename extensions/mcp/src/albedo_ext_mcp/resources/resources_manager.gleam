//// Daemon-owned resource listeners. A session subscribes to a resource of a
//// configured server, or of one its editor supplies, by URI
//// (`resources_ledger`). One linked worker per server holds that server's
//// own persistent client, watches every URI its listening sessions hold, and
//// wakes the sessions an update falls under, so an update wakes an idle
//// session. An editor's server is its session's alone, and while the editor
//// supplies no server of that name it has no worker and its subscriptions
//// report why.
////
//// A 2026-07-28 server watches the URIs on one `subscriptions/listen`
//// stream, opened again with the new set when it changes (2026-07-28
//// server/resources, "Subscriptions"). An older server is sent
//// `resources/subscribe` and `resources/unsubscribe` per URI (2025-11-25
//// server/resources, "Subscriptions"). Updates to one URI that arrive
//// within `coalesce_ms` of the first wake each session once.
////
//// The manager rereads the stored subscriptions once a tick and the server
//// settings of the servers they name. It starts a worker for a new server,
//// tells a running one when its definition or URIs changed, and stops the
//// servers no listening session watches any more. A worker closes its
//// connection when told Stop and ends with the manager it is linked to,
//// after which the client's owner death closes the connection.
////
//// Workers keep the channel listeners' rule: a worker reports through the
//// manager, which records only what the server's current worker says, and a
//// server gets no new worker until the one told to stop is down.

import albedo_bytes/scalars
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/channels/channels_ledger.{type Status}
import albedo_ext_mcp/channels/channels_manager.{
  type Refusal, type Standing, Ended, Listening, Suspended, Unreachable,
  Unusable,
}
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_subscriptions.{
  type ResourceNotice, Unwatched, Updated, Watching,
}
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/leases.{type Leases}
import albedo_ext_mcp/protocol/resources_wire
import albedo_ext_mcp/resources/resources_ledger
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
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// How often the manager rereads the stored subscriptions.
const tick_ms = 2000

const startup_timeout_ms = 5000

/// How long a worker waits in the lease queue before leaving its open due.
const claim_timeout_ms = 60_000

/// Most opens allowed at once, across every worker.
const max_network_leases = 8

/// How long a worker waits before its first retry of a server that did not
/// open, and the longest it waits, which is also how long a subscription the
/// server ended waits before it is asked for again.
const retry_first_ms = 1000

const retry_limit_ms = 60_000

/// How long updates to one URI gather before the sessions are woken.
const coalesce_ms = 1000

/// The most URIs whose updates gather for one wake; updates to more are
/// dropped until it.
const pending_limit = 256

/// Scalars of a server's reason kept in a subscription's detail.
const detail_limit = 256

/// One open connection, as its worker holds it.
pub type Opened {
  Opened(
    /// The client's process, which the worker monitors.
    pid: Pid,
    /// Whether the server speaks 2026-07-28, which watches on a listen
    /// stream rather than per URI.
    modern: Bool,
    /// Has the client watch these URIs and hear what becomes of them.
    watch: fn(List(String), fn(ResourceNotice) -> Nil) -> Nil,
    /// Sends one request whose params are a resource `uri`, as an older
    /// server's `resources/subscribe` and `resources/unsubscribe` are.
    request: fn(String, String) -> Result(Nil, String),
    /// Closes the connection within a bounded wait.
    close: fn() -> Nil,
  )
}

/// The reads and effects a manager uses, so a test can place each one.
/// `seams` builds production's.
pub type Seams {
  Seams(
    /// The stored subscriptions, read once a tick.
    watches: fn() -> Result(List(resources_ledger.Watch), String),
    /// A session's standing for the subscriptions to servers from a source.
    standing: fn(String, Source) -> Standing,
    /// Removes the subscriptions of a session that ended.
    end_session: fn(String) -> Nil,
    /// One server, read once a tick while it is watched.
    config: fn(Origin) -> Result(events_config.Config, events_config.Missing),
    /// Opens one server's client for the calling worker, which owns it.
    open: fn(Origin, events_config.Config) -> Result(Opened, Refusal),
    /// Wakes the sessions an update to a URI of a server falls under.
    post: fn(Origin, String) -> Result(Int, String),
    /// Records where a server's listener stands for some of its URIs.
    report: fn(Origin, List(String), Status, Option(String)) -> Nil,
  )
}

/// Production's seams over the extension's store and the daemon's inbox.
pub fn seams(
  scope: storage.Storage,
  inbox: input.Inbox,
  deliverable: channels_ledger.Deliverable,
  standing: fn(String, Source) -> Standing,
  editor: events_config.Editor,
) -> Seams {
  Seams(
    watches: fn() { resources_ledger.watches(scope) },
    standing:,
    end_session: fn(session) {
      let _removed = resources_ledger.end_session(scope, session)
      Nil
    },
    config: events_config.read(_, editor),
    open: fn(server, config) { open(scope, server, config) },
    post: fn(server, uri) {
      resources_ledger.post(scope, inbox, deliverable, server, uri)
    },
    report: fn(server, uris, status, detail) {
      let _reported =
        resources_ledger.report(scope, server, uris, status, detail)
      Nil
    },
  )
}

/// Opens `server`'s client with the calling worker as its owner, when the
/// server lets clients subscribe to its resources. An editor's server is its
/// session's alone, so the client names that session; a configured one
/// serves every session and names none.
fn open(
  scope: storage.Storage,
  server: Origin,
  config: events_config.Config,
) -> Result(Opened, Refusal) {
  let session = case server {
    origin.ConfiguredServer(_) -> None
    origin.EditorServer(session:, ..) -> identity.of(scope, session)
  }
  use opened <- result.try(
    endpoint.open(
      server.server,
      config.definition,
      config.secret,
      endpoint.Owner(process.self()),
      session,
    )
    |> result.map_error(fn(refusal) {
      case refusal {
        endpoint.Unavailable(failure) -> Unreachable(failure.reason)
        endpoint.SignIn(reason) ->
          Unreachable("the MCP server requires a sign-in: " <> reason)
      }
    }),
  )
  case client.resource_updates(opened.client) {
    False -> {
      endpoint.close(opened)
      Error(Unusable("the server does not offer resource subscriptions"))
    }
    True ->
      Ok(
        Opened(
          pid: endpoint.pid(opened),
          modern: client.modern(opened.client),
          watch: fn(uris, notify) {
            client.watch_resources(opened.client, uris, notify)
          },
          request: fn(method, uri) {
            let params = json.object([#("uri", json.string(uri))])
            client.request(
              opened.client,
              method,
              json.to_string(params),
              opened.call_timeout,
            )
            |> result.replace(Nil)
            |> result.map_error(events_wire.failure_text)
          },
          close: fn() { endpoint.close(opened) },
        ),
      )
  }
}

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
  /// Where `worker`'s listener for `server` stands for `uris` now.
  Reported(
    worker: Pid,
    server: Origin,
    uris: List(String),
    status: Status,
    detail: Option(String),
  )
  /// A linked worker (or linked parent) exited.
  WorkerExited(process.ExitMessage)
}

/// What the manager tells a worker.
type Command {
  /// Keep watching these URIs with this server definition.
  Keep(config: events_config.Config, uris: List(String))
  Stop
}

/// What a worker was last told, so an unchanged server is left alone:
/// `events_config.Config.connection` and the URIs.
type Sent {
  Sent(connection: String, uris: List(String))
}

type Worker {
  Worker(pid: Pid, tell: Subject(Command), sent: Sent)
}

type State {
  State(
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Origin, Worker),
    leases: Leases,
    /// The watched servers that cannot be opened now, with why, as last
    /// reported, so each change is reported once.
    refused: Dict(Origin, #(List(String), String)),
    /// The workers told to stop that are not yet down.
    stopping: Dict(Origin, Pid),
    /// Per-server crash count and earliest monotonic retry time after an
    /// abnormal worker exit, preventing tight respawn loops.
    crash_backoff: Dict(Origin, #(Int, Int)),
  )
}

/// What a worker's loop keeps.
type Context {
  Context(
    seams: Seams,
    manager: Subject(Message),
    server: Origin,
    /// What the manager says next.
    wake: Subject(Command),
  )
}

type Timer {
  /// Wake the sessions for the updates gathered.
  Flush
  /// Ask again for a subscription the server ended.
  Rewatch
}

/// A worker's connection: the client process it monitors, the client's
/// operations, and the updates gathered since the first not yet posted.
type Connected {
  Connected(
    /// The `events_config.Config.connection` it was opened with.
    connection: String,
    monitor: process.Monitor,
    opened: Opened,
    pending: Set(String),
    /// Updates dropped past `pending_limit` since the last wake.
    dropped: Int,
    /// The last status reported for each URI, for periodic reconciliation.
    reported: Dict(String, #(Status, Option(String))),
    /// Notices and timers for this connection only; old callbacks cannot act
    /// on a replacement connection.
    notices: Subject(ResourceNotice),
    timers: Subject(Timer),
  )
}

/// Where a worker is.
type Held {
  /// No connection, and the next attempt is due at `retry_at`.
  Waiting(failures: Int, retry_at: Int)
  /// The server offers no resource subscriptions as it is configured, so it
  /// is not asked again until its definition changes.
  Unarmed(connection: String, reason: String)
  Armed(Connected)
}

/// What a wait ended with.
type Wait {
  Told(Command)
  Heard(ResourceNotice)
  Timed(Timer)
  /// The connection's client process ended.
  Lost
  /// The wait ran out.
  Idle
}

pub fn start(seams: Seams) -> Result(actor.Started(Nil), actor.StartError) {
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
        dict.new(),
        dict.new(),
        dict.new(),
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
    Reported(worker, server, uris, status, detail) -> {
      case dict.get(state.workers, server) {
        Ok(held) if held.pid == worker ->
          state.seams.report(server, uris, status, detail)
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
      let _tick = albedo_clock.send_after(state.self, tick_ms, Tick)
      actor.continue(State(..state, leases: leases.sweep(state.leases)))
    }
  }
}

/// Isolate abnormal worker exits so one failing server logs, reports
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
    Ok(#(server, _)), _, process.Normal ->
      actor.continue(
        State(
          ..state,
          workers: dict.delete(state.workers, server),
          crash_backoff: dict.delete(state.crash_backoff, server),
        ),
      )
    Ok(#(server, worker)), _, reason -> {
      log.error(
        "MCP resource worker for "
        <> server.server
        <> " crashed: "
        <> endpoint.exit_summary(reason),
      )
      state.seams.report(
        server,
        worker.sent.uris,
        channels_ledger.Unavailable,
        Some("the resource listener crashed unexpectedly"),
      )
      let crashes = case dict.get(state.crash_backoff, server) {
        Ok(#(previous, _)) -> previous + 1
        Error(Nil) -> 1
      }
      let retry_at =
        now() + albedo_clock.delay_ms(endpoint.crash_backoff_ms(crashes))
      actor.continue(
        State(
          ..state,
          workers: dict.delete(state.workers, server),
          crash_backoff: dict.insert(state.crash_backoff, server, #(
            crashes,
            retry_at,
          )),
        ),
      )
    }
    _, Ok(#(server, _)), _ ->
      actor.continue(
        State(..state, stopping: dict.delete(state.stopping, server)),
      )
    Error(Nil), Error(Nil), process.Normal -> actor.continue(state)
    Error(Nil), Error(Nil), _ -> actor.stop()
  }
}

/// Start and stop workers for the servers the subscriptions ask for. A
/// failed read changes nothing: live listeners stay up rather than being
/// stopped on a guess.
fn reconcile(state: State) -> State {
  case state.seams.watches(), dict.is_empty(state.workers) {
    Error(_), _ -> state
    // What was reported goes, so a server watched again says again why it is
    // not listened to.
    Ok([]), True ->
      State(..state, refused: dict.new(), crash_backoff: dict.new())
    Ok(watches), _ -> {
      let #(wanted, refused) =
        watched(state.seams, watches)
        |> dict.to_list
        |> list.map(fn(entry) {
          let #(server, uris) = entry
          case state.seams.config(server) {
            Ok(config) -> Ok(#(server, #(config, uris)))
            Error(missing) ->
              Error(#(server, #(uris, events_config.missing_text(missing))))
          }
        })
        |> result.partition
      let refused = dict.from_list(refused)
      dict.each(refused, fn(server, refusal) {
        case dict.get(state.refused, server) == Ok(refusal) {
          True -> Nil
          False ->
            state.seams.report(
              server,
              refusal.0,
              channels_ledger.Unavailable,
              Some(refusal.1),
            )
        }
      })
      let wanted = dict.from_list(wanted)
      let crash_backoff =
        dict.filter(state.crash_backoff, fn(server, _) {
          dict.has_key(wanted, server)
        })
      let #(workers, stopping) = apply(State(..state, crash_backoff:), wanted)
      State(..state, workers:, refused:, stopping:, crash_backoff:)
    }
  }
}

/// The URIs each server's listening sessions watch, in order and once each.
/// A session that ended has its subscriptions removed; a suspended one is
/// asked again next tick.
fn watched(
  seams: Seams,
  watches: List(resources_ledger.Watch),
) -> Dict(Origin, List(String)) {
  let standings =
    list.map(watches, standing_key)
    |> list.unique
    |> list.map(fn(key) { #(key, seams.standing(key.0, key.1)) })
    |> dict.from_list
  dict.each(standings, fn(key, standing) {
    case standing {
      Ended -> seams.end_session(key.0)
      Listening | Suspended -> Nil
    }
  })
  watches
  |> list.filter(fn(watch) {
    dict.get(standings, standing_key(watch)) == Ok(Listening)
  })
  |> list.group(fn(watch) { watch.server })
  |> dict.map_values(fn(_, held) {
    list.map(held, fn(watch) { watch.uri })
    |> list.unique
    |> list.sort(string.compare)
  })
}

fn standing_key(watch: resources_ledger.Watch) -> #(String, Source) {
  #(watch.session, origin.source(watch.server))
}

/// The workers to keep and the ones told to stop. A wanted server whose
/// stopped worker is still up waits for a later tick.
fn apply(
  state: State,
  wanted: Dict(Origin, #(events_config.Config, List(String))),
) -> #(Dict(Origin, Worker), Dict(Origin, Pid)) {
  let #(kept, stopping) =
    dict.fold(
      state.workers,
      #(dict.new(), state.stopping),
      fn(found, server, worker) {
        let #(kept, stopping) = found
        case dict.get(wanted, server) {
          Error(Nil) -> {
            process.send(worker.tell, Stop)
            #(kept, dict.insert(stopping, server, worker.pid))
          }
          Ok(#(config, uris)) -> {
            let sent = Sent(config.connection, uris)
            case sent == worker.sent {
              True -> Nil
              False -> process.send(worker.tell, Keep(config, uris))
            }
            #(dict.insert(kept, server, Worker(..worker, sent:)), stopping)
          }
        }
      },
    )
  let current = now()
  let workers =
    dict.fold(wanted, kept, fn(workers, server, want) {
      let backed_off = case dict.get(state.crash_backoff, server) {
        Ok(#(_, retry_at)) -> retry_at > current
        Error(Nil) -> False
      }
      case
        dict.has_key(workers, server)
        || dict.has_key(stopping, server)
        || backed_off
      {
        True -> workers
        False ->
          case spawn_worker(state, server, want) {
            Ok(worker) -> dict.insert(workers, server, worker)
            Error(Nil) -> workers
          }
      }
    })
  #(workers, stopping)
}

fn spawn_worker(
  state: State,
  server: Origin,
  want: #(events_config.Config, List(String)),
) -> Result(Worker, Nil) {
  let #(config, uris) = want
  let State(seams:, self: manager, ..) = state
  // Linked: a manager that is killed takes its workers with it.
  use #(pid, wake) <- result.map(
    albedo_process.start_linked_worker(
      network_context.spawn,
      startup_timeout_ms,
      fn(wake) {
        let context = Context(seams, manager, server, wake)
        step(context, config, uris, Waiting(0, now()))
      },
    ),
  )
  Worker(pid, wake, Sent(config.connection, uris))
}

/// Keep this server's listener until the manager stops it: open the server,
/// watch the URIs, and wait for what the manager, the client or a timer
/// says next.
fn step(
  context: Context,
  config: events_config.Config,
  uris: List(String),
  held: Held,
) -> Nil {
  case held {
    Waiting(failures, retry_at) ->
      case await(context, None, Some(int.max(0, retry_at - now()))) {
        Told(Stop) -> Nil
        Told(Keep(next, uris)) ->
          step(context, next, uris, open_held(context, next, uris, 0))
        // What a connection that ended had queued: nothing replays it.
        Heard(_) | Timed(_) -> step(context, config, uris, held)
        Lost | Idle ->
          step(
            context,
            config,
            uris,
            open_held(context, config, uris, failures),
          )
      }
    Unarmed(connection, reason) ->
      case await(context, None, None) {
        Told(Stop) -> Nil
        Told(Keep(next, uris)) if next.connection == connection -> {
          report(context, uris, channels_ledger.Unavailable, Some(reason))
          step(context, next, uris, held)
        }
        Told(Keep(next, uris)) ->
          step(context, next, uris, open_held(context, next, uris, 0))
        Heard(_) | Timed(_) | Lost | Idle -> step(context, config, uris, held)
      }
    Armed(connection) -> armed(context, config, uris, connection)
  }
}

fn armed(
  context: Context,
  config: events_config.Config,
  uris: List(String),
  connection: Connected,
) -> Nil {
  case await(context, Some(connection), None) {
    Told(Stop) -> close(connection)
    // A changed URI set needs no new connection; a changed definition does.
    Told(Keep(next, wanted)) if next.connection == connection.connection ->
      case rewatch(context, connection, uris, wanted) {
        Ok(connection) -> step(context, next, wanted, Armed(connection))
        // The server may still send updates for a URI it did not confirm
        // dropping; a new connection holds only what is watched.
        Error(Nil) -> {
          close(connection)
          step(context, next, wanted, open_held(context, next, wanted, 0))
        }
      }
    Told(Keep(next, wanted)) -> {
      close(connection)
      step(context, next, wanted, open_held(context, next, wanted, 0))
    }
    Heard(notice) ->
      armed(context, config, uris, heard(context, uris, connection, notice))
    Timed(Flush) -> armed_flush(context, config, uris, connection)
    Timed(Rewatch) -> {
      let updates = watch(context, connection.opened, uris, connection.notices)
      armed(context, config, uris, remember(connection, updates))
    }
    // Opened again after one backoff step, so a server that keeps dropping
    // its connection cannot spin the worker.
    Lost -> {
      let reason = "the connection to the server ended"
      report(context, uris, channels_ledger.Connecting, Some(reason))
      step(context, config, uris, retrying(1))
    }
    Idle -> {
      rereport(context, connection)
      armed(context, config, uris, connection)
    }
  }
}

fn armed_flush(
  context: Context,
  config: events_config.Config,
  uris: List(String),
  connection: Connected,
) -> Nil {
  set.each(connection.pending, wake(context, _))
  case connection.dropped {
    0 -> Nil
    dropped ->
      log.warning(
        "MCP server "
        <> context.server.server
        <> " named more than "
        <> int.to_string(pending_limit)
        <> " updated resources within a second; "
        <> int.to_string(dropped)
        <> " updates were dropped",
      )
  }
  let connection = Connected(..connection, pending: set.new(), dropped: 0)
  armed(context, config, uris, connection)
}

/// What the client said of the URIs: an update gathers until its timer, the
/// server's agreement is reported, and a subscription it ended is asked for
/// again after the longest retry.
fn heard(
  context: Context,
  uris: List(String),
  connection: Connected,
  notice: ResourceNotice,
) -> Connected {
  case notice {
    Updated(uri) -> gathered(uris, connection, uri)
    Watching(agreed) -> {
      report(context, agreed, channels_ledger.Listening, None)
      let missing = list.filter(uris, fn(uri) { !list.contains(agreed, uri) })
      report(
        context,
        missing,
        channels_ledger.Unavailable,
        Some("the server did not agree to watch it"),
      )
      let connection =
        remember_status(connection, agreed, channels_ledger.Listening, None)
      remember_status(
        connection,
        missing,
        channels_ledger.Unavailable,
        Some("the server did not agree to watch it"),
      )
    }
    Unwatched(reason, True) -> {
      report(context, uris, channels_ledger.Connecting, Some(reason))
      remember_status(
        connection,
        uris,
        channels_ledger.Connecting,
        Some(reason),
      )
    }
    Unwatched(reason, False) -> {
      report(context, uris, channels_ledger.Unavailable, Some(reason))
      let _rewatch =
        albedo_clock.send_after(connection.timers, retry_limit_ms, Rewatch)
      remember_status(
        connection,
        uris,
        channels_ledger.Unavailable,
        Some(reason),
      )
    }
  }
}

/// `connection` with an update to `uri` gathered for the next wake. One that
/// no watched URI covers is ignored, and one past `pending_limit` URIs is
/// counted and dropped, so a server naming URIs nobody watches costs neither
/// memory nor writes.
fn gathered(
  uris: List(String),
  connection: Connected,
  uri: String,
) -> Connected {
  let pending = connection.pending
  use <- bool.guard(
    when: set.contains(pending, uri)
      || !list.any(uris, resources_wire.covers(_, uri)),
    return: connection,
  )
  use <- bool.guard(
    when: set.size(pending) >= pending_limit,
    return: Connected(..connection, dropped: connection.dropped + 1),
  )
  case set.is_empty(pending) {
    True -> {
      let _flush =
        albedo_clock.send_after(connection.timers, coalesce_ms, Flush)
      Nil
    }
    False -> Nil
  }
  Connected(..connection, pending: set.insert(pending, uri))
}

/// Has the client watch `uris`. An older server is asked per URI, each
/// reported as it answers; a 2026-07-28 server's agreement comes back as
/// a notice.
fn watch(
  context: Context,
  opened: Opened,
  uris: List(String),
  notices: Subject(ResourceNotice),
) -> List(#(String, #(Status, Option(String)))) {
  opened.watch(uris, process.send(notices, _))
  case opened.modern {
    True -> []
    False -> list.map(uris, subscribe(context, opened, _))
  }
}

/// Watches `wanted` in place of `uris`: a 2026-07-28 server on a new listen
/// stream, an older one by subscribing to the URIs added and unsubscribing
/// from the ones dropped. Error when the server did not confirm dropping one,
/// each logged.
fn rewatch(
  context: Context,
  connection: Connected,
  uris: List(String),
  wanted: List(String),
) -> Result(Connected, Nil) {
  let opened = connection.opened
  let added = list.filter(wanted, fn(uri) { !list.contains(uris, uri) })
  case opened.modern {
    True -> opened.watch(wanted, process.send(connection.notices, _))
    False -> Nil
  }
  let updates = list.map(added, subscribe(context, opened, _))
  let unconfirmed =
    list.filter(uris, fn(uri) { !list.contains(wanted, uri) })
    |> list.filter(unconfirmed(context, opened, _))
  case unconfirmed {
    [] ->
      Ok(remember(
        Connected(..connection, reported: trim(connection.reported, wanted)),
        updates,
      ))
    _ -> Error(Nil)
  }
}

/// Whether the server did not confirm unsubscribing from `uri`.
fn unconfirmed(context: Context, opened: Opened, uri: String) -> Bool {
  case opened.request("resources/unsubscribe", uri) {
    Ok(Nil) -> False
    Error(reason) -> {
      log.warning(
        "MCP server "
        <> context.server.server
        <> " did not confirm unsubscribing from "
        <> uri
        <> ": "
        <> scalars.take(reason, detail_limit),
      )
      True
    }
  }
}

fn subscribe(
  context: Context,
  opened: Opened,
  uri: String,
) -> #(String, #(Status, Option(String))) {
  case opened.request("resources/subscribe", uri) {
    Ok(Nil) -> {
      report(context, [uri], channels_ledger.Listening, None)
      #(uri, #(channels_ledger.Listening, None))
    }
    Error(reason) -> {
      let detail = Some(scalars.take(reason, detail_limit))
      report(context, [uri], channels_ledger.Unavailable, detail)
      #(uri, #(channels_ledger.Unavailable, detail))
    }
  }
}

/// Wake the sessions the update to `uri` reaches. One the inbox has no room
/// for is dropped and logged.
fn wake(context: Context, uri: String) -> Nil {
  case context.seams.post(context.server, uri) {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning(
        "MCP resource update from "
        <> context.server.server
        <> " was not posted: "
        <> reason,
      )
  }
}

fn remember_status(
  connection: Connected,
  uris: List(String),
  status: Status,
  detail: Option(String),
) -> Connected {
  let reported =
    list.fold(uris, connection.reported, fn(reported, uri) {
      dict.insert(reported, uri, #(status, detail))
    })
  Connected(..connection, reported: reported)
}

fn remember(
  connection: Connected,
  updates: List(#(String, #(Status, Option(String)))),
) -> Connected {
  list.fold(updates, connection, fn(connection, update) {
    let #(uri, #(status, detail)) = update
    remember_status(connection, [uri], status, detail)
  })
}

fn trim(
  reported: Dict(String, #(Status, Option(String))),
  uris: List(String),
) -> Dict(String, #(Status, Option(String))) {
  dict.filter(reported, fn(uri, _) { list.contains(uris, uri) })
}

fn rereport(context: Context, connection: Connected) -> Nil {
  dict.each(connection.reported, fn(uri, status) {
    let #(standing, detail) = status
    report(context, [uri], standing, detail)
  })
}

/// Tell the manager where this worker's listener stands for `uris`.
fn report(
  context: Context,
  uris: List(String),
  status: Status,
  detail: Option(String),
) -> Nil {
  case uris {
    [] -> Nil
    _ ->
      process.send(
        context.manager,
        Reported(process.self(), context.server, uris, status, detail),
      )
  }
}

fn close(connection: Connected) -> Nil {
  process.demonitor_process(connection.monitor)
  connection.opened.close()
}

/// Open the server's client under a lease and watch the URIs, and report
/// where the listener stands now.
fn open_held(
  context: Context,
  config: events_config.Config,
  uris: List(String),
  failures: Int,
) -> Held {
  let opened =
    leases.hold(context.manager, Claim, Release, claim_timeout_ms, fn() {
      context.seams.open(context.server, config)
    })
  case opened {
    // No lease came in time, so nothing was opened.
    Error(Nil) -> retrying(failures + 1)
    Ok(Error(Unreachable(reason))) -> {
      report(context, uris, channels_ledger.Connecting, Some(reason))
      retrying(failures + 1)
    }
    Ok(Error(Unusable(reason))) -> {
      report(context, uris, channels_ledger.Unavailable, Some(reason))
      Unarmed(config.connection, reason)
    }
    Ok(Ok(opened)) -> {
      let monitor = process.monitor(opened.pid)
      let notices = process.new_subject()
      let timers = process.new_subject()
      let connection =
        Connected(
          config.connection,
          monitor,
          opened,
          set.new(),
          0,
          dict.from_list(
            list.map(uris, fn(uri) {
              #(uri, #(channels_ledger.Connecting, None))
            }),
          ),
          notices,
          timers,
        )
      Armed(remember(connection, watch(context, opened, uris, notices)))
    }
  }
}

/// Wait for the manager's next word, a notice, a timer, or the connection's
/// end, for at most `timeout` milliseconds when one is given.
fn await(
  context: Context,
  connection: Option(Connected),
  timeout: Option(Int),
) -> Wait {
  let selector =
    process.new_selector()
    |> process.select_map(context.wake, Told)
  let selector = case connection {
    Some(connection) ->
      selector
      |> process.select_map(connection.notices, Heard)
      |> process.select_map(connection.timers, Timed)
      |> process.select_specific_monitor(connection.monitor, fn(_) { Lost })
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

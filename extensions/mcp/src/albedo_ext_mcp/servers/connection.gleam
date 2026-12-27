//// One server's connection for one prepared bundle: an owned process that
//// holds the server's client, dials it when a call finds none, and
//// discovers it again when the server says a list changed. Calls wait while
//// it dials; a client that drops is dialled again by the next call. A
//// `Check` start dials once adopted to confirm the saved catalogue. Either a
//// check or a refresh that finds a changed catalogue saves it and tells the
//// watcher, so the session can refresh. It also answers the routes'
//// catalogue lookups (`inspect`) over its bounded operations, so the
//// catalogue lives here and not in the composition. `connector.gleam`
//// decides; this process owns the monitors, attempts and clients.
////
//// Dial and refresh workers are linked to the trapping connector so none
//// outlives a killed one, and monitored so a worker that dies without a
//// result still settles its attempt. A dial attempt keeps its client until
//// the connector has taken ownership of it and acknowledged the attempt; a
//// result for an attempt that is no longer current closes its own client.

import albedo_bytes/ids
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/servers/connector
import albedo_ext_mcp/servers/endpoint.{
  type Catalogue, type Endpoint, type Seams,
}
import albedo_ext_mcp/servers/preparation
import albedo_ext_mcp/servers/servers
import albedo_ext_mcp/servers/watcher.{type Watcher}
import albedo_process
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/mcp_check
import albedo_sdk/network_context
import albedo_sdk/worker
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What a call asking for the client is told.
pub type Answer {
  Available(Endpoint)
  NeedsSignIn(reason: String)
  Unavailable
}

/// What a dial attempt produced: an opened server, with the catalogue a
/// check confirmed or saved, or why it did not open.
pub type Dial {
  Opened(endpoint: Endpoint, catalogue: Option(Catalogue))
  Refused(endpoint.Refusal)
}

/// A connector's business messages, received only once adopted.
pub type Message {
  /// A call's request for the client.
  Request(reply: Subject(Answer))
  /// A lookup that never starts a dial.
  Current(reply: Subject(Option(Endpoint)))
  /// A dial attempt's result. The attempt holds its client until
  /// `accepted` hears that the connector owns it.
  Dialled(attempt: Reference, result: Dial, accepted: Subject(Nil))
  /// The client `client` said a list changed.
  ListChanged(client: Pid)
  Refreshed(attempt: Reference, found: Option(Catalogue))
  /// A lookup to run over the operations this connector serves and their
  /// generation.
  Inspect(run: fn(List(catalogue.Operation), Int) -> Nil)
}

const start_ms = 5000

/// How long a catalogue lookup waits for the connector.
const inspect_ms = 5000

/// A running connector, as its bundle holds it.
pub opaque type Link {
  Link(name: String, handle: worker.Handle, inbox: Subject(Message), wait: Int)
}

/// The catalogue served and its generation, a number no other catalogue
/// this VM serves has had, so a listing cursor can tell it was replaced.
type Known {
  Known(
    catalogue: Catalogue,
    generation: Int,
    fingerprint: String,
    save: preparation.Save,
  )
}

type Policy =
  connector.State(
    #(Endpoint, Monitor),
    Reference,
    #(Pid, Monitor),
    Subject(Answer),
  )

type State {
  State(
    name: String,
    config: Dynamic,
    secrets: Dynamic,
    watcher: Watcher,
    known: Known,
    limit: Int,
    policy: Policy,
    inbox: Subject(Message),
    session: Option(client.Identity),
    seams: Seams,
  )
}

/// Why a dial runs: to confirm a saved catalogue, or for a waiting call.
type Purpose {
  Confirm(expected: Catalogue, fingerprint: String, save: preparation.Save)
  Redial
}

type Next {
  Signal(worker.Signal)
  Business(Message)
  DialDown
  ClientDown
  RefreshDown
  Exited
}

/// Starts `name`'s connector for `owner`, serving the first `limit`
/// operations of its catalogue. A `Connected` start's cold client moves to
/// the connector before it reports ready; Error when it cannot.
pub fn start(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  catalogue: Catalogue,
  limit: Int,
  start: preparation.Start,
  watcher: Watcher,
  owner: extension.PreparationOwner,
  session: Option(client.Identity),
  seams: Seams,
) -> Result(Link, Nil) {
  use #(startup, call) <- result.try(servers.timeouts(config))
  // The check's catalogue is `catalogue`; the closures below capture only
  // the server, so the connector's heap holds one copy of it.
  let #(fingerprint, save, connected) = case start {
    preparation.Check(_, fingerprint, save) -> #(fingerprint, save, None)
    preparation.Connected(server, fingerprint, save) -> #(
      fingerprint,
      save,
      Some(server),
    )
  }
  use #(handle, inbox) <- result.map(worker.spawn_owned(
    owner,
    start_ms,
    fn() {
      let inbox = process.new_subject()
      let state =
        State(
          name:,
          config:,
          secrets:,
          watcher:,
          known: Known(catalogue, ids.unique_int(), fingerprint, save),
          limit:,
          policy: connector.new(),
          inbox:,
          session:,
          seams:,
        )
      case connected {
        None -> Ok(#(state, inbox))
        Some(server) ->
          case transfer(seams, server) {
            Ok(Nil) -> Ok(#(held(state, server), inbox))
            Error(Nil) -> {
              endpoint.close(server)
              Error(Nil)
            }
          }
      }
    },
    fn(state, lifetime) {
      let adopted = State(..state, policy: connector.adopt(state.policy))
      case connected {
        None -> dial(adopted, Confirm(state.known.catalogue, fingerprint, save))
        Some(_) -> adopted
      }
      |> loop(lifetime)
    },
    stop,
  ))
  Link(name, handle, inbox, startup + call)
}

pub fn name(link: Link) -> String {
  link.name
}

pub fn handle(link: Link) -> worker.Handle {
  link.handle
}

/// The connector's business inbox, for the ownership tests.
pub fn inbox(link: Link) -> Subject(Message) {
  link.inbox
}

/// The connector's client, waiting while it dials. Unavailable when the
/// connector is gone or does not answer within the server's startup and
/// call timeouts.
pub fn request(link: Link) -> Answer {
  actor_call.try_call(link.inbox, link.wait, Request)
  |> result.unwrap(Unavailable)
}

/// The connected endpoint, or `None` without starting a dial.
pub fn current(link: Link) -> Option(Endpoint) {
  actor_call.try_call(link.inbox, link.wait, Current)
  |> result.unwrap(None)
}

/// `run` over the operations the connector serves, run in its process so
/// the catalogue is not copied to the caller. Error when the connector is
/// gone, does not answer within 5 s, or `run` crashes.
pub fn inspect(
  link: Link,
  run: fn(List(catalogue.Operation)) -> a,
) -> Result(a, Nil) {
  inspect_generation(link, fn(operations, _) { run(operations) })
}

/// `inspect` with the catalogue's generation, which changes whenever a
/// check or refresh replaces the catalogue with a different one.
pub fn inspect_generation(
  link: Link,
  run: fn(List(catalogue.Operation), Int) -> a,
) -> Result(a, Nil) {
  actor_call.try_call(link.inbox, inspect_ms, fn(reply) {
    Inspect(fn(operations, generation) {
      process.send(
        reply,
        albedo_protect.attempt(fn() { run(operations, generation) }),
      )
    })
  })
  |> result.replace_error(Nil)
  |> result.try(result.replace_error(_, Nil))
}

/// The client moves to the calling connector. A crash counts as a refusal:
/// a transfer that may have happened before its reply was lost leaves the
/// caller to close the client.
fn transfer(seams: Seams, server: Endpoint) -> Result(Nil, Nil) {
  albedo_protect.attempt(fn() { seams.transfer(server.client, process.self()) })
  |> result.unwrap(Error(Nil))
}

fn held(state: State, server: Endpoint) -> State {
  let inbox = state.inbox
  let pid = endpoint.pid(server)
  client.on_change(server.client, fn() { process.send(inbox, ListChanged(pid)) })
  State(
    ..state,
    policy: connector.hold(state.policy, #(server, process.monitor(pid))),
  )
}

fn loop(state: State, lifetime: worker.Lifetime) -> Nil {
  let policy = state.policy
  let selector = connection_selector(state, lifetime)
  case process.selector_receive_forever(selector) {
    Signal(worker.Ended) -> stop(state)
    Signal(worker.Adoption(caller, reply)) -> {
      worker.acknowledge(lifetime, caller, reply)
      loop(state, lifetime)
    }
    Business(message) -> loop(handle_message(state, message), lifetime)
    DialDown -> {
      answer_waiters(connector.waiters(policy), Unavailable)
      loop(State(..state, policy: connector.dial_finished(policy)), lifetime)
    }
    ClientDown -> {
      stop_refresh(connector.refresh_attempt(policy))
      loop(State(..state, policy: connector.connection_lost(policy)), lifetime)
    }
    RefreshDown ->
      loop(State(..state, policy: connector.refresh_failed(policy)), lifetime)
    Exited -> loop(state, lifetime)
  }
}

fn connection_selector(
  state: State,
  lifetime: worker.Lifetime,
) -> process.Selector(Next) {
  let policy = state.policy
  let selector =
    worker.signals(lifetime)
    |> process.map_selector(Signal)
    |> process.select_map(state.inbox, Business)
    |> process.select_trapped_exits(fn(_) { Exited })
  let selector = case connector.dial_attempt(policy) {
    Some(#(_, #(_, monitor))) ->
      process.select_specific_monitor(selector, monitor, fn(_) { DialDown })
    None -> selector
  }
  let selector = case connector.connection(policy) {
    Some(#(_, monitor)) ->
      process.select_specific_monitor(selector, monitor, fn(_) { ClientDown })
    None -> selector
  }
  case connector.refresh_attempt(policy) {
    connector.Refreshing(_, #(_, monitor), _) ->
      process.select_specific_monitor(selector, monitor, fn(_) { RefreshDown })
    connector.Idle -> selector
  }
}

fn handle_message(state: State, message: Message) -> State {
  let policy = state.policy
  case message {
    Current(reply) -> {
      process.send(
        reply,
        option.map(connector.connection(policy), fn(pair) { pair.0 }),
      )
      state
    }
    Request(reply) -> {
      let #(next, action) = connector.request(policy, reply)
      let state = State(..state, policy: next)
      case action {
        connector.Available(#(server, _)) -> {
          process.send(reply, Available(server))
          state
        }
        connector.StartDial -> dial(state, Redial)
        connector.Waiting -> state
        connector.Unavailable -> {
          process.send(reply, Unavailable)
          state
        }
      }
    }
    Dialled(attempt, result, accepted) ->
      case
        connector.accepts_dial(policy, attempt),
        connector.dial_attempt(policy)
      {
        True, Some(#(_, #(_, monitor))) -> {
          let result = transfer_dial(state, result)
          process.send(accepted, Nil)
          process.demonitor_process(monitor)
          install_dial(state, result)
        }
        _, _ -> {
          close_dial(result)
          state
        }
      }
    ListChanged(pid) ->
      case connector.connection(policy) {
        Some(#(server, _)) ->
          case pid == endpoint.pid(server) {
            True -> refresh(state)
            False -> state
          }
        None -> state
      }
    Inspect(run) -> {
      run(
        list.take(state.known.catalogue.0, state.limit),
        state.known.generation,
      )
      state
    }
    Refreshed(attempt, found) -> handle_refreshed(state, attempt, found)
  }
}

fn handle_refreshed(
  state: State,
  attempt: Reference,
  found: Option(Catalogue),
) -> State {
  let policy = state.policy
  let current = connector.refresh_attempt(policy)
  case connector.refresh_finished(policy, attempt), current {
    #(_, connector.Obsolete), _ -> state
    #(next, completion), connector.Refreshing(_, #(_, monitor), _) -> {
      process.demonitor_process(monitor)
      let updated = refreshed(State(..state, policy: next), found)
      case completion {
        connector.Repeat -> refresh(updated)
        _ -> updated
      }
    }
    // A finished refresh was current, so it was Refreshing.
    _, connector.Idle -> state
  }
}

fn refreshed(state: State, found: Option(Catalogue)) -> State {
  case found {
    Some(catalogue) if catalogue != state.known.catalogue ->
      State(
        ..state,
        known: Known(..state.known, catalogue:, generation: ids.unique_int()),
      )
    _ -> state
  }
}

/// Discovers the held server again in the background; a change reported
/// meanwhile runs it once more afterwards.
fn refresh(state: State) -> State {
  let #(next, begin) = connector.request_refresh(state.policy)
  let state = State(..state, policy: next)
  case begin, connector.connection(next) {
    True, Some(#(server, _)) -> start_refresh(state, server)
    _, _ -> state
  }
}

fn start_refresh(state: State, server: Endpoint) -> State {
  let attempt = reference.new()
  let State(name:, watcher:, inbox:, seams:, known:, ..) = state
  let pid =
    network_context.spawn(fn() {
      let found = case seams.discover(server) {
        Ok(found) if found == known.catalogue -> Ok(None)
        Ok(found) ->
          case save(known.save, name, known.fingerprint, found) {
            Ok(Nil) -> {
              watcher.report(watcher, name)
              Ok(Some(found))
            }
            Error(Nil) -> Error(Nil)
          }
        Error(_) -> Ok(None)
      }
      // A save that failed ends this worker without a result, which settles
      // the attempt like any other worker death.
      case found {
        Ok(found) -> process.send(inbox, Refreshed(attempt, found))
        Error(Nil) -> Nil
      }
    })
  let monitor = process.monitor(pid)
  State(
    ..state,
    policy: connector.refresh_started(state.policy, attempt, #(pid, monitor)),
  )
}

fn save(
  save: preparation.Save,
  name: String,
  fingerprint: String,
  found: Catalogue,
) -> Result(Nil, Nil) {
  case
    albedo_protect.attempt(fn() {
      save(name, fingerprint, catalogue.encode(found))
    })
  {
    Ok(Nil) -> Ok(Nil)
    Error(_) -> {
      log.error("MCP server " <> name <> ": its catalogue could not be saved")
      Error(Nil)
    }
  }
}

fn dial(state: State, purpose: Purpose) -> State {
  let attempt = reference.new()
  let connector_pid = process.self()
  let State(name:, config:, secrets:, watcher:, inbox:, session:, seams:, ..) =
    state
  let pid =
    network_context.spawn(fn() {
      let watching = process.monitor(connector_pid)
      let accepted = process.new_subject()
      // Until accepted, the client must die with this attempt, not wait for
      // the longer-lived connector to end.
      let owner = endpoint.Owner(process.self())
      case
        dialled(name, config, secrets, purpose, watcher, owner, session, seams)
      {
        Error(Nil) -> Nil
        Ok(result) -> {
          process.send(inbox, Dialled(attempt, result, accepted))
          process.new_selector()
          |> process.select_map(accepted, fn(_) { Nil })
          |> process.select_specific_monitor(watching, fn(_) { Nil })
          |> process.selector_receive_forever
        }
      }
    })
  let monitor = process.monitor(pid)
  State(
    ..state,
    policy: connector.dial_started(state.policy, attempt, #(pid, monitor)),
  )
}

/// Error when a changed catalogue could not be saved: the attempt ends
/// without a result, which leaves its waiters unavailable.
fn dialled(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  purpose: Purpose,
  watcher: Watcher,
  owner: endpoint.Owners,
  session: Option(client.Identity),
  seams: Seams,
) -> Result(Dial, Nil) {
  case purpose {
    Redial ->
      Ok(
        case
          endpoint.open_through(name, config, secrets, owner, session, seams)
        {
          Ok(server) -> Opened(server, None)
          Error(refusal) -> Refused(refusal)
        },
      )
    Confirm(expected, fingerprint, store) ->
      case endpoint.connect(name, config, secrets, owner, session, seams) {
        Ok(#(server, found)) if found == expected ->
          Ok(Opened(server, Some(expected)))
        Ok(#(server, found)) ->
          case save(store, name, fingerprint, found) {
            Ok(Nil) -> {
              watcher.report(watcher, name)
              Ok(Opened(server, Some(found)))
            }
            Error(Nil) -> {
              endpoint.close(server)
              Error(Nil)
            }
          }
        Error(refusal) -> Ok(Refused(refusal))
      }
  }
}

/// Keeps the attempt alive until its client has acknowledged its new owner.
fn transfer_dial(state: State, result: Dial) -> Dial {
  case result {
    Opened(server, _) ->
      case transfer(state.seams, server) {
        Ok(Nil) -> result
        Error(Nil) -> {
          endpoint.close(server)
          Refused(
            endpoint.Unavailable(
              open_failure.new(
                mcp_check.Unreachable,
                "the MCP client ended before its connector took it",
                [],
              ),
            ),
          )
        }
      }
    Refused(_) -> result
  }
}

fn install_dial(state: State, result: Dial) -> State {
  let policy = state.policy
  case result {
    Opened(server, found) -> {
      let state = refreshed(state, found)
      let holding =
        held(State(..state, policy: connector.dial_finished(policy)), server)
      answer_waiters(connector.waiters(policy), Available(server))
      holding
    }
    Refused(refusal) -> {
      answer_waiters(connector.waiters(policy), case refusal {
        endpoint.SignIn(reason) -> NeedsSignIn(reason)
        endpoint.Unavailable(_) -> Unavailable
      })
      State(..state, policy: connector.dial_finished(policy))
    }
  }
}

fn answer_waiters(waiters: List(Subject(Answer)), answer: Answer) -> Nil {
  case waiters {
    [] -> Nil
    [waiter, ..rest] -> {
      process.send(waiter, answer)
      answer_waiters(rest, answer)
    }
  }
}

fn close_dial(result: Dial) -> Nil {
  case result {
    Opened(server, _) -> endpoint.close(server)
    Refused(_) -> Nil
  }
}

/// Answers every waiter, ends both attempts, closes the client, and closes
/// any dial result still queued.
fn stop(state: State) -> Nil {
  let closing = connector.closing(state.policy)
  answer_waiters(connector.waiters(closing), Unavailable)
  case connector.dial_attempt(closing) {
    Some(#(_, attempt)) -> stop_attempt(attempt)
    None -> Nil
  }
  stop_refresh(connector.refresh_attempt(closing))
  case connector.connection(closing) {
    Some(#(server, _)) -> endpoint.close(server)
    None -> Nil
  }
  close_pending(state.inbox)
}

fn stop_refresh(refresh: connector.Refresh(Reference, #(Pid, Monitor))) -> Nil {
  case refresh {
    connector.Refreshing(_, attempt, _) -> stop_attempt(attempt)
    connector.Idle -> Nil
  }
}

fn stop_attempt(attempt: #(Pid, Monitor)) -> Nil {
  let #(pid, monitor) = attempt
  albedo_process.unlink_and_kill(pid)
  worker.await_down(
    pid,
    monitor,
    albedo_clock.monotonic_ms() + albedo_clock.delay_ms(endpoint.close_ms),
    endpoint.close_ms,
  )
}

/// Ending, this process drops the other queued messages: a waiting call
/// sees it exit.
fn close_pending(inbox: Subject(Message)) -> Nil {
  case process.receive(inbox, 0) {
    Ok(Dialled(_, result, _)) -> {
      close_dial(result)
      close_pending(inbox)
    }
    Ok(_) -> close_pending(inbox)
    Error(Nil) -> Nil
  }
}

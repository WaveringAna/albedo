//// The MCP watcher: its recovery policy, and the owned process that holds
//// it, probes offline servers, and asks the session to refresh.

import albedo_clock
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub opaque type State {
  State(reasons: List(String), retry_ms: Int, wait_ms: Int, next_ms: Int)
}

pub fn new(retry_ms: Int, now_ms: Int) -> State {
  State([], retry_ms, retry_ms, now_ms + retry_ms)
}

/// `state` with the reason `name` changed what it offers, kept once however
/// often the server says so before the session refreshes.
pub fn changed(state: State, name: String) -> State {
  let reason = "MCP server " <> name <> " changed what it offers"
  case list.contains(state.reasons, reason) {
    True -> state
    False -> State(..state, reasons: list.append(state.reasons, [reason]))
  }
}

/// A queued turn end survives later activity in the same mailbox burst.
fn coalesce(turn_ended: Bool, later_ended: Bool) -> Bool {
  turn_ended || later_ended
}

pub fn should_probe(state: State, has_offline: Bool, now_ms: Int) -> Bool {
  state.reasons == [] && has_offline && now_ms >= state.next_ms
}

/// Called after all probes finish, using their completion time for the deadline.
pub fn probed(state: State, reachable: List(String), now_ms: Int) -> State {
  case reachable {
    [] ->
      State(
        ..state,
        next_ms: now_ms + state.wait_ms,
        wait_ms: int.min(state.wait_ms * 2, state.retry_ms * 20),
      )
    names ->
      State(
        ..state,
        reasons: list.map(names, fn(name) {
          "MCP server " <> name <> " is reachable again"
        }),
        wait_ms: state.retry_ms,
        next_ms: now_ms,
      )
  }
}

/// Keep the reason pending until replacement closes this watcher. A refresh
/// request does not acknowledge that the session has applied it.
pub fn refresh_reason(state: State, turn_ended: Bool) -> Option(String) {
  case turn_ended, state.reasons {
    True, [reason, ..] -> Some(reason)
    _, _ -> None
  }
}

// The watcher process. Servers offline at preparation are probed when the
// session shows activity, never on a timer, so an idle daemon does not poll a
// dead host. A server found up, or one whose connector found its catalogue
// changed, waits for a turn to end and then asks for the refresh, repeating
// until the session takes it (which closes this handle and with it the
// watcher).

const start_ms = 5000

/// A running watcher, as its bundle holds it.
pub opaque type Watcher {
  Watcher(
    handle: worker.Handle,
    changes: Subject(String),
    events: Subject(Event),
  )
}

/// What the session observer needs: the event inbox alone, since each
/// closure is copied into every process that holds it.
pub opaque type Observer {
  Observer(events: Subject(Event))
}

type Event {
  Event(turn_ended: Bool, refresh: fn(String) -> Nil)
}

type Next {
  Signal(worker.Signal)
  Changed(String)
  Observed(Event)
}

/// Starts the watcher for `offline` servers, each a name and whether it
/// opens now.
pub fn start(
  owner: extension.PreparationOwner,
  offline: List(#(String, fn() -> Bool)),
  retry_ms: Int,
) -> Result(Watcher, Nil) {
  use #(handle, #(changes, events)) <- result.map(
    worker.spawn_owned(
      owner,
      start_ms,
      fn() {
        let inboxes = #(process.new_subject(), process.new_subject())
        Ok(#(inboxes, inboxes))
      },
      fn(inboxes, lifetime) {
        watch(
          inboxes.0,
          inboxes.1,
          offline,
          new(retry_ms, albedo_clock.monotonic_ms()),
          lifetime,
        )
      },
      fn(_) { Nil },
    ),
  )
  Watcher(handle, changes, events)
}

pub fn handle(watcher: Watcher) -> worker.Handle {
  watcher.handle
}

pub fn observer(watcher: Watcher) -> Observer {
  Observer(watcher.events)
}

/// Tells the watcher that `name`'s connector saved a changed catalogue.
pub fn report(watcher: Watcher, name: String) -> Nil {
  process.send(watcher.changes, name)
}

/// Tells the watcher what its session just did. `refresh` takes the reason a
/// server is back and asks the session to prepare its tools again.
pub fn observe(
  observer: Observer,
  turn_ended: Bool,
  refresh: fn(String) -> Nil,
) -> Nil {
  process.send(observer.events, Event(turn_ended, refresh))
}

fn watch(
  changes: Subject(String),
  events: Subject(Event),
  offline: List(#(String, fn() -> Bool)),
  policy: State,
  lifetime: worker.Lifetime,
) -> Nil {
  let next =
    worker.signals(lifetime)
    |> process.map_selector(Signal)
    |> process.select_map(changes, Changed)
    |> process.select_map(events, Observed)
    |> process.selector_receive_forever
  case next {
    Signal(worker.Ended) -> Nil
    Signal(worker.Adoption(caller, reply)) -> {
      worker.acknowledge(lifetime, caller, reply)
      watch(changes, events, offline, policy, lifetime)
    }
    Changed(name) ->
      watch(changes, events, offline, changed(policy, name), lifetime)
    Observed(Event(turn_ended, refresh)) -> {
      let ended = folded(events, turn_ended)
      let policy = maybe_probe(offline, policy)
      case refresh_reason(policy, ended) {
        Some(reason) -> refresh(reason)
        None -> Nil
      }
      watch(changes, events, offline, policy, lifetime)
    }
  }
}

/// Folds the activity already queued behind one event. The first event
/// supplies the callback for the entire burst.
fn folded(events: Subject(Event), turn_ended: Bool) -> Bool {
  case process.receive(events, 0) {
    Ok(Event(later, _)) -> folded(events, coalesce(turn_ended, later))
    Error(Nil) -> turn_ended
  }
}

fn maybe_probe(offline: List(#(String, fn() -> Bool)), policy: State) -> State {
  use <- bool.guard(
    when: !should_probe(policy, offline != [], albedo_clock.monotonic_ms()),
    return: policy,
  )
  let back =
    list.filter_map(offline, fn(server) {
      case server.1() {
        True -> Ok(server.0)
        False -> Error(Nil)
      }
    })
  probed(policy, back, albedo_clock.monotonic_ms())
}

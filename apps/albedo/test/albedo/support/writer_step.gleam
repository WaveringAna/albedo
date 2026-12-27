//// Steps a store's writer one queue at a time until a chosen run waits
//// behind a held gate, so a test can act inside the window that run's
//// commit opens. The gate is a run that blocks the writer; a coordinator
//// process lets the writer through one batch at a time and reads the queued
//// runs' callback names from the writer's mailbox.
////
//// Each gate is its own coordinator. Test modules run in parallel, so a gate
//// is never found by a registered name: two held at once would collide.

import albedo_clock
import albedo_process
import albedo_property/poll
import albedo_sdk/store.{type Store}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/string

/// A coordinator holding a store's writer.
pub opaque type Gate {
  Gate(requests: Subject(Request))
}

type Request {
  HoldBefore(pattern: String, reply: Subject(String))
  Queued(pattern: String, reply: Subject(String))
  Release(reply: Subject(String))
}

/// The writer's run that blocks it, by the subject that lets it go.
type Held =
  Subject(Nil)

/// How long one request may take: a queue the writer drains slowly, or a
/// run the test is still about to queue, under a loaded host.
const step_ms = 20_000

/// Holds `store`'s writer now; nothing queued after this runs until a
/// release. Returns once the gate holds the writer, or fails with the
/// reason the coordinator stopped. How long holding takes depends on what
/// the writer is running, which the test's own deadline bounds.
pub fn start(store: Store) -> Gate {
  let started = process.new_subject()
  let coordinator =
    process.spawn_unlinked(fn() {
      let requests = process.new_subject()
      let held = enter(gate(store))
      process.send(started, requests)
      serve(store, held, requests)
    })
  let monitor = process.monitor(coordinator)
  let outcome =
    process.new_selector()
    |> process.select_map(started, Ok)
    |> process.select_specific_monitor(monitor, fn(down) { Error(down) })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  case outcome {
    Ok(requests) -> Gate(requests)
    Error(down) -> panic as { "writer gate failed: " <> string.inspect(down) }
  }
}

/// Lets the writer through, one batch at a time, until a run whose callback
/// names `pattern` is queued behind the gate.
pub fn hold_before(gate: Gate, pattern: String) -> String {
  ask(gate, HoldBefore(pattern, _))
}

/// Waits until a run whose callback names `pattern` is queued behind the
/// gate.
pub fn queued(gate: Gate, pattern: String) -> String {
  ask(gate, Queued(pattern, _))
}

pub fn release(gate: Gate) -> String {
  ask(gate, Release)
}

/// Waits until `store`'s writer has at least one queued message behind the
/// currently running callback.
pub fn await_message(store: Store, timeout_ms: Int) -> Nil {
  await_message_loop(
    store.owner(store),
    albedo_clock.monotonic_ms() + timeout_ms,
  )
}

fn await_message_loop(owner: Pid, deadline: Int) -> Nil {
  let arrived =
    poll.eventually_by(deadline, 5, fn() {
      case messages(owner) {
        [_, ..] -> True
        [] -> False
      }
    })
  case arrived {
    True -> Nil
    False -> panic as "writer never received a queued message"
  }
}

/// The coordinator's answer. A call fails at once when the coordinator
/// stops, and after 30 s when it never answers.
fn ask(gate: Gate, request: fn(Subject(String)) -> Request) -> String {
  process.call(gate.requests, 30_000, request)
}

fn serve(store: Store, held: Held, requests: Subject(Request)) -> Nil {
  case process.receive(requests, 60_000) {
    Ok(HoldBefore(pattern, reply)) -> {
      let held = step(store, held, pattern, deadline())
      process.send(reply, "held")
      serve(store, held, requests)
    }
    Ok(Queued(pattern, reply)) -> {
      let _ = wait_for(store, names(pattern), deadline())
      process.send(reply, "queued")
      serve(store, held, requests)
    }
    Ok(Release(reply)) -> {
      process.send(held, Nil)
      process.send(reply, "released")
    }
    // A test that never released its gate must not leave the writer held.
    Error(Nil) -> process.send(held, Nil)
  }
}

fn step(store: Store, held: Held, pattern: String, deadline: Int) -> Held {
  let queued = wait_for(store, fn(_) { True }, deadline)
  case list.any(queued, names(pattern)) {
    True -> held
    False -> {
      // An alone run ends the writer's batch: what is queued now commits
      // and is delivered before the next gate holds it again.
      let next = gate(store)
      process.send(held, Nil)
      step(store, enter(next), pattern, deadline)
    }
  }
}

fn names(pattern: String) -> fn(String) -> Bool {
  string.contains(_, pattern)
}

/// The names of the queued runs once one of them is `wanted`.
fn wait_for(
  store: Store,
  wanted: fn(String) -> Bool,
  deadline: Int,
) -> List(String) {
  let found =
    poll.until_deadline(deadline, 5, fn() {
      let queued = list.flat_map(messages(store.owner(store)), run_names)
      case list.any(queued, wanted) {
        True -> Ok(queued)
        False -> Error(Nil)
      }
    })
  case found {
    Ok(queued) -> queued
    Error(Nil) -> {
      let queued = list.flat_map(messages(store.owner(store)), run_names)
      panic as { "never queued; the writer holds " <> string.inspect(queued) }
    }
  }
}

/// A queued writer run is delivered as `{Tag, {run, Caller, Name, Alone,
/// Run}}`: its own name, then the names of the closures it captured. A
/// write the session queues through a shared helper is named only by the
/// closure it wraps.
fn run_names(message: Dynamic) -> List(String) {
  let run = {
    use tag <- decode.subfield([1, 0], atom.decoder())
    use name <- decode.subfield([1, 2], decode.string)
    use run <- decode.subfield([1, 4], decode.dynamic)
    decode.success(#(tag, name, run))
  }
  case decode.run(message, run) {
    Ok(#(tag, name, run)) ->
      case atom.to_string(tag) {
        "run" -> [name, ..inner(run, 4)]
        _ -> []
      }
    Error(_) -> []
  }
}

/// The names of the closures `callback` captured, `depth` levels down.
fn inner(callback: Dynamic, depth: Int) -> List(String) {
  case depth {
    0 -> []
    _ ->
      environment(callback, atom.create("env")).1
      |> list.filter(is_function)
      |> list.flat_map(fn(captured) {
        [albedo_process.callback_name(captured), ..inner(captured, depth - 1)]
      })
  }
}

/// Queues a gate that runs alone on the writer and blocks it until opened.
/// The writer sends the subject that opens it once the gate runs.
fn gate(store: Store) -> Subject(Held) {
  let entered = process.new_subject()
  store.queue_alone(store, fn(_db) {
    let open = process.new_subject()
    process.send(entered, open)
    let _ = process.receive(open, 60_000)
    Nil
  })
  entered
}

fn enter(entered: Subject(Held)) -> Held {
  let assert Ok(held) = process.receive(entered, step_ms)
    as "the writer never ran the gate"
  held
}

fn deadline() -> Int {
  albedo_clock.monotonic_ms() + step_ms
}

fn messages(pid: Pid) -> List(Dynamic) {
  process_info(pid, atom.create("messages")).1
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, List(Dynamic))

@external(erlang, "erlang", "fun_info")
fn environment(callback: Dynamic, item: Atom) -> #(Atom, List(Dynamic))

@external(erlang, "erlang", "is_function")
fn is_function(value: Dynamic) -> Bool

//// Hold a session's dependencies still and check its actor keeps answering.
//// `sys:suspend` holds the runtime actor as a kernel stop it runs inline
//// would; the calls here send the session's own messages, which only an
//// in-process test can send, and read the held actors' mailboxes.

import albedo/session
import albedo_clock
import albedo_process/actor_call
import albedo_property/poll as test_poll
import albedo_protect
import albedo_sdk/store.{type Store}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/string

/// An actor operation `start` runs off the test process.
pub type Kind {
  Awaited
  Release
  Unload
}

/// A message a held actor's mailbox can be waiting for, by the record tag
/// it carries somewhere inside.
pub type Tag {
  ObserveLoaded
  Reset
  Delete
  WorkspaceReset
}

pub fn suspend(pid: Pid) -> Nil {
  assert sys_suspend(pid) == ok()
}

pub fn resume(pid: Pid) -> Nil {
  assert sys_resume(pid) == ok()
}

/// Runs one actor operation off the test process and sends its outcome,
/// inspected, to `reply`.
pub fn start(
  session: session.Session,
  kind: Kind,
  reply: Subject(String),
) -> Nil {
  process.spawn(fn() {
    let outcome = case kind {
      Unload -> string.inspect(actor.call(session, 30_000, session.Unload))
      Release ->
        string.inspect(
          actor.call(session, 40_000, session.Release(_, False, True)),
        )
      Awaited -> {
        let observe = actor.call(session, 5000, session.ReadAwaited)
        string.inspect(observe())
      }
    }
    process.send(reply, outcome)
  })
  Nil
}

/// With the actor suspended, waits for a message tagged `tag` in its
/// mailbox, queues a summary read behind it, resumes the actor, and returns
/// that read.
pub fn summary_behind(
  session: session.Session,
  tag: Tag,
) -> Result(session.Summary, String) {
  let assert Ok(owner) = process.subject_owner(session)
  wait_tagged(owner, tag_name(tag))
  let summary = process.new_subject()
  process.spawn(fn() {
    process.send(
      summary,
      session.summary(session, within: session.read_timeout_ms),
    )
  })
  wait_summaries(owner, 1)
  resume(owner)
  let assert Ok(read) = process.receive(summary, 30_000)
    as "the summary read behind the held message was not answered"
  read
}

/// Whether the actor answers a summary read within a second.
pub fn responsive(session: session.Session) -> Bool {
  case actor_call.try_call(session, 1000, session.ReadSummary) {
    Ok(_) -> True
    Error(_) -> False
  }
}

/// Waits until a message tagged `tag` waits in `pid`'s mailbox.
pub fn wait_queued(pid: Pid, tag: Tag) -> Nil {
  wait_tagged(pid, tag_name(tag))
}

/// Waits until `count` summary reads wait in `pid`'s mailbox together.
pub fn wait_summaries(pid: Pid, count: Int) -> Nil {
  use <- wait("the summary reads were not queued together")
  list.count(messages(pid), tagged(_, "read_summary")) >= count
}

/// Sends the session the late kernel announcement a runtime sends.
pub fn announce(session: session.Session) -> Nil {
  process.send(session, session.KernelJobs)
}

/// Hold the single capture loan, not the ordinary readers a mutation uses.
pub fn with_capture_held(ledger: Store, run: fn() -> a) -> a {
  let held = process.new_subject()
  process.spawn(fn() {
    use _ <- store.capture_snapshot(ledger)
    let release = process.new_subject()
    process.send(held, release)
    let _ = process.receive(release, 60_000)
    Nil
  })
  let assert Ok(release) = process.receive(held, 10_000)
    as "the capture reader was not held"
  use <- albedo_protect.finally(after: fn() { process.send(release, Nil) })
  run()
}

pub fn wait_reader(caller: Pid) -> Nil {
  use <- wait("the capture caller did not wait for a reader")
  list.contains(stack_modules(caller), "albedo_sqlite@readers")
}

/// Four capture loans queued behind a mutation that snapshots ordinary
/// readers all finish. `home` names the harness's home: only its store's
/// reader pools count, as other tests' runtimes start and stop in the same
/// VM.
pub fn capture_lock_order(session: session.Session, home: String) -> Nil {
  let own = basename(home)
  let assert Ok(owner) = process.subject_owner(session)
  let captures =
    list.map(list.repeat(Nil, 4), fn(_) {
      let assert Ok(observe) = actor.call(session, 5000, session.ReadCapture)
      observe
    })
  let captured = process.new_subject()
  suspend(owner)
  {
    use <- albedo_protect.finally(after: fn() { resume(owner) })
    // This mutation is ahead of CaptureIn and snapshots ordinary readers.
    announce(session)
    let workers =
      list.map(captures, fn(observe) {
        process.spawn(fn() {
          let assert Ok(_) = observe()
          process.send(captured, Nil)
        })
      })
    {
      use <- wait("the capture loans did not reach the reader pool")
      list.all(workers, fn(pid) {
        list.contains(stack_modules(pid), "albedo_sqlite@readers")
      })
    }
    let loans = queued_reader_count(own)
    use <- wait("the capture loans did not queue on the session")
    list.count(messages(owner), tagged(_, "capture_in")) == loans
  }
  // A shared reader pool deadlocks the mutation against the four loans here,
  // and a deadlock never finishes, so the wait only has to outlast a slow
  // host: the loans take turns on one connection, each through the actor,
  // and four took over 5 s on a contended CI runner.
  await_captures(captured, owner)
}

fn queued_reader_count(own: String) -> Int {
  let admissions =
    list.filter_map(processes(), fn(pid) {
      case decode.run(get_label(pid), reader_label()) {
        Ok(label) ->
          case string.contains(label, own) {
            True -> Ok(#(pid, label))
            False -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  // Every queued read is dispatched before this admission-owner barrier.
  list.each(admissions, fn(admission) { get_state(admission.0) })
  case
    list.any(admissions, fn(admission) { string.ends_with(admission.1, "1") })
  {
    True -> 1
    False -> 4
  }
}

fn await_captures(captured: Subject(Nil), owner: Pid) -> Nil {
  let deadline = albedo_clock.monotonic_ms() + 60_000
  list.each(list.repeat(Nil, 4), fn(_) {
    let left = int.max(0, deadline - albedo_clock.monotonic_ms())
    case process.receive(captured, left) {
      Ok(Nil) -> Nil
      Error(Nil) -> {
        let stack = process_info(owner, atom.create("current_stacktrace"))
        process.kill(owner)
        panic as { "capture reader lock inversion: " <> string.inspect(stack) }
      }
    }
  })
}

fn tag_name(tag: Tag) -> String {
  case tag {
    ObserveLoaded -> "observe_loaded"
    Reset -> "reset"
    Delete -> "delete"
    WorkspaceReset -> "workspace_reset"
  }
}

fn wait_tagged(pid: Pid, tag: String) -> Nil {
  use <- wait("no " <> tag <> " message was queued")
  list.any(messages(pid), tagged(_, tag))
}

/// Polls `ready` every 10 ms for up to 10 s.
fn wait(what: String, ready: fn() -> Bool) -> Nil {
  poll(ready, albedo_clock.monotonic_ms() + 10_000, what)
}

fn poll(ready: fn() -> Bool, deadline: Int, what: String) -> Nil {
  case test_poll.eventually_by(deadline, 10, ready) {
    True -> Nil
    False -> panic as what
  }
}

/// Whether `message` is, or holds at any depth, a record tagged `tag`. A
/// required reset or forget counts as a reset or forget.
fn tagged(message: Dynamic, tag: String) -> Bool {
  case is_tuple(message) {
    False -> False
    True -> {
      let elements = tuple_to_list(message)
      case list.first(elements) {
        Ok(first) ->
          atom_named(first, tag)
          || required(elements, tag, "reset", "required_reset")
          || required(elements, tag, "forget", "required_forget")
          || list.any(elements, tagged(_, tag))
        Error(Nil) -> False
      }
    }
  }
}

/// `{required_reset, _}` stands for a reset, `{required_forget, _}` for a
/// forget.
fn required(
  elements: List(Dynamic),
  tag: String,
  wanted: String,
  record: String,
) -> Bool {
  case tag == wanted, elements {
    True, [first, _] -> atom_named(first, record)
    _, _ -> False
  }
}

fn atom_named(value: Dynamic, name: String) -> Bool {
  value == atom.to_dynamic(atom.create(name))
}

fn reader_label() -> decode.Decoder(String) {
  use kind <- decode.field(0, atom.decoder())
  use label <- decode.field(1, decode.string)
  case atom.to_string(kind) {
    "albedo_sqlite_readers" -> decode.success(label)
    _ -> decode.failure("", "reader label")
  }
}

/// The modules on `pid`'s current stack, or none once it has exited.
fn stack_modules(pid: Pid) -> List(String) {
  let frames = decode.at([1], decode.list(decode.at([0], atom.decoder())))
  case
    decode.run(process_info(pid, atom.create("current_stacktrace")), frames)
  {
    Ok(modules) -> list.map(modules, atom.to_string)
    Error(_) -> []
  }
}

fn messages(pid: Pid) -> List(Dynamic) {
  let assert Ok(messages) =
    decode.run(
      process_info(pid, atom.create("messages")),
      decode.at([1], decode.list(decode.dynamic)),
    )
  messages
}

fn basename(path: String) -> String {
  case list.last(string.split(path, "/")) {
    Ok(name) -> name
    Error(Nil) -> path
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "sys", "suspend")
fn sys_suspend(pid: Pid) -> Dynamic

@external(erlang, "sys", "resume")
fn sys_resume(pid: Pid) -> Dynamic

@external(erlang, "sys", "get_state")
fn get_state(pid: Pid) -> Dynamic

@external(erlang, "proc_lib", "get_label")
fn get_label(pid: Pid) -> Dynamic

@external(erlang, "erlang", "processes")
fn processes() -> List(Pid)

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> Dynamic

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_to_list")
fn tuple_to_list(value: Dynamic) -> List(Dynamic)

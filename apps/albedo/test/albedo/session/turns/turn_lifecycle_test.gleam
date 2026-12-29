//// Turns through the real session actor, runtime, and kernel, with only the
//// provider scripted (`support/turn_harness`).
////
//// Defects: preparing a session's composition boots a kernel; a cancelled
//// input's queued preparation cancels the next input instead; a long run of
//// tool steps stops short or loses results; a turn stopped before the
//// provider's first token leaves the session unable to take the next one.
//// Each needs a session actor and a runtime but no HTTP, so the end-to-end
//// versions with their inspection probes are not needed.

import albedo/runtime
import albedo/runtime/ownership_support
import albedo/session
import albedo/session/work/session_run
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_process
import albedo_property
import albedo_property/poll
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string

type Item {
  MessageQueueLen
  TotalHeapSize
  MaxHeapSize
  Links
  MonitoredBy
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Item) -> Dynamic

fn info(pid: Pid, item: Item, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) =
    decode.run(process_info(pid, item), decode.at([1], decoder))
  value
}

fn queue_length(pid: Pid) -> Int {
  info(pid, MessageQueueLen, decode.int)
}

fn runtime_pid(host: runtime.Runtime) -> Pid {
  let assert Ok(pid) = process.subject_owner(host.subject)
  pid
}

fn await_queue(pid: Pid, length: Int, remaining: Int) -> Nil {
  case poll.eventually(remaining, 5, fn() { queue_length(pid) >= length }) {
    True -> Nil
    False -> panic as "the runtime never received the request"
  }
}

pub fn preparing_a_session_boots_no_kernel_test() -> Nil {
  let harness = h.start([], [])
  let assert Ok(prepared) =
    runtime.prepare_session(harness.host, harness.id, harness.workspace)
  assert runtime.tools(prepared) != []
  assert !list.any(runtime.held_kernels(harness.host), fn(held) {
    held.0 == harness.id
  })
  h.stop(harness)
}

pub fn a_cancelled_preparation_does_not_cancel_the_next_input_test() -> Nil {
  let harness = h.start([h.text("next input completed")], [])
  let pid = runtime_pid(harness.host)
  let before = queue_length(pid)
  ownership_support.suspend(pid)
  let cancelled = h.say(harness, "cancel before preparation")
  await_queue(pid, before + 1, 10_000)
  let assert Ok(session.Cancelled) =
    session.cancel_input(harness.session, cancelled, None)
  let _ = h.say(harness, "next input")
  ownership_support.resume(pid)
  h.idle(harness, 20_000)
  let kept = list.map(h.transcript(harness), h.describe)
  assert list.any(kept, string.contains(_, "next input completed"))
  assert !list.any(kept, string.contains(_, "cancel before preparation"))
  assert !list.any(kept, string.contains(_, "could not start"))
  h.stop(harness)
}

const pixel =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

fn step(index: Int) -> h.Reply {
  let code = case index {
    i if i >= 85 && i < 100 ->
      "import base64; show_media(base64.b64decode('" <> pixel <> "'))"
    100 -> "print('x' * 7168)"
    i -> "print(" <> int.to_string(i) <> ")"
  }
  h.python("c" <> int.to_string(index), code)
}

/// More than a hundred tool steps in one turn all run and are answered.
/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn a_turn_of_more_than_a_hundred_tool_steps_completes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let steps = 101
  let reached = process.new_subject()
  let finish = h.Reply([], h.Waits(reached, h.text_turn("finished")))
  let replies =
    list.repeat(Nil, steps)
    |> list.index_map(fn(_, index) { step(index) })
    |> list.append([finish])
  let harness = h.start(replies, [])
  let _ = h.say(harness, "continue for over 100 turns")
  // Spawning the provider copies the request and its callbacks before the
  // helper can set its own heap limit. Check that copy while it waits.
  let assert Ok(release) = process.receive(reached, 120_000)
  let assert Ok(helper) = process.subject_owner(release)
  let words = info(helper, TotalHeapSize, decode.int)
  process.send(release, Nil)
  h.idle(harness, 120_000)
  let requests = h.requests(harness)
  assert list.length(requests) == steps + 1
  let assert Ok(last) = list.last(requests)
  assert list.count(last.input, fn(input) {
      case input {
        types.ToolOutput(_, _, [image]) ->
          case types.image_data(image) {
            types.StoredData(..) -> True
            _ -> False
          }
        _ -> False
      }
    })
    == 15
  assert words < 1_048_576
  let entries = h.transcript(harness)
  let outputs =
    list.count(entries, fn(entry) {
      case entry.input {
        types.ToolOutput(..) -> True
        _ -> False
      }
    })
  assert outputs == steps
  assert list.any(entries, fn(entry) {
    string.contains(h.describe(entry), "finished")
  })
  h.stop(harness)
}

pub fn a_turn_stopped_before_its_first_token_leaves_the_session_ready_test() -> Nil {
  let reached = process.new_subject()
  let harness = h.start([h.Reply([], h.Hangs(reached)), h.text("finished")], [])
  let _ = h.say(harness, "no first token")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  let _ = h.say(harness, "continue")
  h.idle(harness, 20_000)
  assert list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "finished")
  })
  h.stop(harness)
}

type Limit {
  Limit(words: Int, kill: Bool, logged: Bool, binaries: Bool)
}

fn limit(pid: process.Pid) -> Limit {
  let decoder = {
    use words <- decode.field(atom.create("size"), decode.int)
    use kill <- decode.field(atom.create("kill"), decode.bool)
    use logged <- decode.field(atom.create("error_logger"), decode.bool)
    use binaries <- decode.field(
      atom.create("include_shared_binaries"),
      decode.bool,
    )
    decode.success(Limit(words:, kill:, logged:, binaries:))
  }
  info(pid, MaxHeapSize, decoder)
}

const expected = Limit(268_435_456, kill: True, logged: True, binaries: True)

pub fn a_killed_worker_fails_its_turn_and_leaves_the_session_working_test() -> Nil {
  let heard = process.new_subject()
  let reached = process.new_subject()
  let waiting = h.Reply([], h.Waits(reached, h.text_turn("never sent")))
  let harness = h.start([waiting, h.text("still here")], [h.listener(heard)])
  let _ = h.say(harness, "hello")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(helper) = process.subject_owner(release)
  let assert [worker] =
    info(helper, Links, decode.list(albedo_process.pid_decoder()))
  assert limit(worker) == expected
  assert limit(helper) == expected

  let worker_down = process.monitor(worker)
  // A monitor still on its way when the worker dies reports noproc, not killed.
  let watchers =
    info(worker, MonitoredBy, decode.list(albedo_process.pid_decoder()))
  assert list.contains(watchers, process.self())
  // The package tests exceed a small heap limit. Do not allocate 2 GiB here.
  process.kill(helper)
  let assert Ok(process.ProcessDown(_, _, process.Killed)) =
    process.new_selector()
    |> process.select_specific_monitor(worker_down, fn(down) { down })
    |> process.selector_receive(10_000)
  let assert Ok("started") = process.receive(heard, 20_000)
  let assert Ok("failed:" <> reason) = process.receive(heard, 20_000)
  assert string.contains(reason, "was killed")
  assert string.contains(reason, "memory limit")
  assert string.contains(reason, "execution may have had effects")
  h.idle(harness, 20_000)

  let _ = h.say(harness, "are you there")
  h.idle(harness, 60_000)
  let answered =
    h.transcript(harness)
    |> list.any(fn(entry) { string.contains(h.describe(entry), "still here") })
  h.stop(harness)
  assert answered
}

pub fn a_supervised_call_runs_under_the_limit_test() -> Nil {
  let owner = process.new_subject()
  let _ =
    session_run.supervised(
      owner,
      10_000,
      fn(_) { Ok(limit(process.self())) },
      fn(outcome) { outcome },
    )
  assert process.receive(owner, 15_000) == Ok(session_run.Done(Ok(expected)))
}

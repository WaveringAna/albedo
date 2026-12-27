//// The kernel driver's cell lifecycle, replayed against a model.
////
//// A waiter that gets no answer hangs a turn until its deadline, and one
//// answered twice gives a stale result to a later call. A timer the driver
//// no longer armed must change nothing: a stale deadline would interrupt
//// the next cell, a stale backstop a cell backgrounded again. Frames go out
//// in one unbroken sequence, or the kernel drops or replays them. E2E cannot
//// order these events, so this test calls `driver_owner.step` on a
//// test clock, with this process standing in for the kernel's relay, and
//// compares each step with a model of who is waiting, what runs in the
//// background, and which host calls were answered.

import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/kernel/process/process_probe
import albedo/kernel/process/supervision
import albedo/kernel/process/wedge
import albedo/kernel/protocol/wire
import albedo_property
import albedo_property/poll
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/charlist
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

// The operations, over two cells and two host calls so they collide.

type Status {
  Finished
  Failed
  Background
}

type Op {
  /// A turn runs cell `cell`.
  Exec(cell: Int)
  /// The kernel ends a cell, or says it went to the background.
  Done(cell: Int, status: Status)
  /// The waiting cell's deadline: the armed timer, or one armed earlier.
  Deadline(current: Bool)
  /// A backgrounded cell's backstop, armed now or earlier.
  BackstopFires(cell: Int, current: Bool)
  /// A reattach timer from an earlier loss.
  StaleReattach
  /// The kernel calls the host, or calls again with the same id.
  Call(call: Int)
  /// Time passes.
  Advance(ms: Int)
}

fn op() -> Generator(Op) {
  let cell = qcheck.bounded_int(0, 1)
  // Timers are mostly the armed one, so the stale ones stand out against
  // a cell that the armed one would act on.
  let current =
    qcheck.from_weighted_generators(#(3, qcheck.return(True)), [
      #(1, qcheck.return(False)),
    ])
  let status =
    qcheck.from_weighted_generators(#(2, qcheck.return(Background)), [
      #(1, qcheck.return(Finished)),
      #(1, qcheck.return(Failed)),
    ])
  qcheck.from_weighted_generators(#(3, qcheck.map(cell, Exec)), [
    #(3, qcheck.map2(cell, status, Done)),
    #(2, qcheck.map(current, Deadline)),
    #(3, qcheck.map2(cell, current, BackstopFires)),
    #(1, qcheck.return(StaleReattach)),
    #(1, qcheck.map(qcheck.bounded_int(0, 1), Call)),
    #(1, qcheck.map(qcheck.bounded_int(0, 5000), Advance)),
  ])
}

fn cell_id(cell: Int) -> String {
  case cell {
    0 -> "s/a"
    _ -> "s/b"
  }
}

// The model.

type Model {
  Model(
    /// The cell a turn waits for, and which waiter that is.
    active: option.Option(#(Int, Int)),
    /// Cells the kernel backgrounded and has not ended.
    running: Set(Int),
    /// Host calls answered.
    answered: Set(Int),
  )
}

/// What the model expects one step to do.
type Expect {
  Expect(answers: List(#(Int, Answer)), frames: List(String))
}

type Answer {
  Busy
  Result(status: String)
}

// The harness.

type Harness {
  Harness(
    state: driver.State,
    model: Model,
    waiters: List(Subject(Result(String, driver.Error))),
    now: Int,
    in_seq: Int,
    out_seq: Int,
    ledger: Subject(LedgerMessage),
  )
}

type LedgerMessage {
  Claim(call: String, reply: Subject(link.CallState))
  Replied(call: String)
}

/// The link's host-call ledger: a call runs once, and a resend of an
/// answered call is left to the outbox.
fn ledger() -> Subject(LedgerMessage) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    ledger_loop(subject, dict.new())
  })
  let assert Ok(subject) = process.receive(ready, 10_000)
  subject
}

fn ledger_loop(
  subject: Subject(LedgerMessage),
  calls: Dict(String, Bool),
) -> Nil {
  case process.receive_forever(subject) {
    Claim(call, reply) -> {
      let #(state, calls) = case dict.get(calls, call) {
        Error(Nil) -> #(link.Fresh, dict.insert(calls, call, False))
        Ok(True) -> #(link.Answered, calls)
        Ok(False) -> #(link.Unknown, calls)
      }
      process.send(reply, state)
      ledger_loop(subject, calls)
    }
    Replied(call) -> ledger_loop(subject, dict.insert(calls, call, True))
  }
}

fn fake_link(ledger: Subject(LedgerMessage)) -> link.Link {
  link.Link(
    ..kernel_link_fixture.new(),
    call: fn(id) { process.call(ledger, 1000, fn(reply) { Claim(id, reply) }) },
    reply: fn(id, _, _, _) {
      process.send(ledger, Replied(id))
      Ok(Nil)
    },
  )
}

fn start() -> Harness {
  // Every test runs in this one process: what an earlier driver wrote to
  // its relay, such as the close of a kernel it ended, is not this one's.
  let _ = drain(launch.commands(process.self(), process.self()), [])
  let ledger = ledger()
  // Timers go nowhere: the test delivers each tick itself.
  let nowhere = process.new_subject()
  let state =
    driver.State(
      ..driver.detached(
        process.self(),
        fake_link(ledger),
        fn(_, _) { "{\"ok\":true,\"value\":null}" },
        "model",
      ),
      conn: Some(driver.Relay(process.self())),
      // A kernel that has greeted: frames go out as they are numbered.
      greeted: True,
      clock: driver.Clock(
        now: fn() { 0 },
        wall: fn() { 0 },
        after: fn(_, tick) { process.send_after(nowhere, 1_000_000_000, tick) },
        sample: fn(_) { panic as "the model never samples a process" },
      ),
    )
  Harness(
    state:,
    model: Model(active: None, running: set.new(), answered: set.new()),
    waiters: [],
    now: 0,
    in_seq: 0,
    out_seq: 0,
    ledger:,
  )
}

fn step(harness: Harness, message: driver.Message) -> Harness {
  let state =
    driver.State(
      ..harness.state,
      clock: driver.Clock(..harness.state.clock, now: {
        let now = harness.now
        fn() { now }
      }),
    )
  case driver_owner.step(state, message) {
    driver.Continue(next) -> Harness(..harness, state: next)
    driver.Halt -> panic as "the driver ended"
  }
}

/// A frame from the kernel, under the next sequence number.
fn kernel_frame(harness: Harness, frame: json.Json) -> Harness {
  let seq = harness.in_seq + 1
  let packet =
    json.object([
      #("seq", json.int(seq)),
      #("ack", json.int(harness.out_seq)),
      #("frame", frame),
    ])
    |> json.to_string
    |> bit_array.from_string
  step(Harness(..harness, in_seq: seq), driver.FromKernel(native.Data(packet)))
}

fn status_name(status: Status) -> String {
  case status {
    Finished -> "ok"
    Failed -> "error"
    Background -> "backgrounded"
  }
}

/// Applies one operation to the driver and to the model, and says what the
/// model expects the driver to have answered and sent.
fn apply(harness: Harness, op: Op) -> #(Harness, Expect, Bool) {
  case op {
    Exec(cell) -> exec_cell(harness, cell)
    Done(cell, status) -> finish_cell(harness, cell, status)
    Deadline(current) -> fire_deadline(harness, current)
    BackstopFires(cell, current) -> fire_backstop(harness, cell, current)
    StaleReattach -> #(
      step(harness, driver.FromTimer(driver.ReattachTimer(reference.new()))),
      Expect([], []),
      True,
    )
    Call(call) -> receive_call(harness, call)
    Advance(ms) -> #(
      Harness(..harness, now: harness.now + ms),
      Expect([], []),
      False,
    )
  }
}

fn exec_cell(harness: Harness, cell: Int) -> #(Harness, Expect, Bool) {
  let model = harness.model
  let reply = process.new_subject()
  let waiter = list.length(harness.waiters)
  let data =
    wire.encode(wire.Execute(
      id: cell_id(cell),
      turn: None,
      code: "pass",
      durable: False,
      max_edge: 0,
      text_only: True,
      media: [],
      max_fps: None,
      clip_room: 0,
      max_clip_bytes: 0,
      snapshots: False,
      cell_metrics: False,
      timeout_ms: 1000,
    ))
  let harness =
    Harness(..harness, waiters: list.append(harness.waiters, [reply]))
  let harness =
    step(
      harness,
      driver.FromCaller(driver.Execute(reply, cell_id(cell), data, 1000, None)),
    )
  case model.active {
    Some(_) -> #(harness, Expect([#(waiter, Busy)], []), False)
    None -> #(
      Harness(..harness, model: Model(..model, active: Some(#(cell, waiter)))),
      Expect([], ["execute"]),
      False,
    )
  }
}

fn fire_deadline(harness: Harness, current: Bool) -> #(Harness, Expect, Bool) {
  // The driver's own tag is only how the test names the armed timer;
  // whether one is armed is the model's to say.
  let armed = current && harness.model.active != None
  let tag = case armed, harness.state.active {
    True, Some(active) -> active.tag
    _, _ -> reference.new()
  }
  let harness = step(harness, driver.FromTimer(driver.CellDeadline(tag)))
  let frames = case armed {
    True -> ["interrupt"]
    False -> []
  }
  #(harness, Expect([], frames), !armed)
}

fn fire_backstop(
  harness: Harness,
  cell: Int,
  current: Bool,
) -> #(Harness, Expect, Bool) {
  let armed = current && set.contains(harness.model.running, cell)
  let token = case armed, dict.get(harness.state.running, cell_id(cell)) {
    True, Ok(running) -> running.timer
    _, _ -> reference.new()
  }
  let harness =
    step(harness, driver.FromTimer(driver.Backstop(cell_id(cell), token)))
  let frames = case armed {
    True -> ["interrupt"]
    False -> []
  }
  #(harness, Expect([], frames), !armed)
}

/// Every answer any waiter has received since the last look.
fn answers(harness: Harness) -> List(#(Int, Answer)) {
  list.index_map(harness.waiters, fn(reply, index) {
    drain(reply, [])
    |> list.map(fn(answer) {
      #(index, case answer {
        Error(driver.Busy) -> Busy
        Ok(text) ->
          Result(
            json.parse(text, decode.at(["status"], decode.string))
            |> result.unwrap("?"),
          )
        Error(other) -> Result(string.inspect(other))
      })
    })
  })
  |> list.flatten
}

fn drain(subject: Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// The frames the driver wrote to its relay since the last look: their
/// types, after checking each carries the next sequence number.
fn frames(harness: Harness) -> #(Harness, List(String)) {
  let commands = launch.commands(process.self(), process.self())
  let written = drain(commands, [])
  list.fold(written, #(harness, []), fn(acc, command) {
    let #(harness, types) = acc
    let assert launch.Command(data) = command as "the driver closed its relay"
    let text =
      bytes_tree.to_bit_array(data) |> bit_array.to_string |> result.unwrap("")
    case
      json.parse(text, {
        use seq <- decode.optional_field(
          "seq",
          None,
          decode.map(decode.int, Some),
        )
        use kind <- decode.optional_field(
          "frame",
          "",
          decode.at(["type"], decode.string),
        )
        decode.success(#(seq, kind))
      })
    {
      // An acknowledgement carries no sequence number of its own.
      Ok(#(None, _)) -> #(harness, types)
      Ok(#(Some(seq), kind)) -> {
        assert seq == harness.out_seq + 1
          as { "frame out of sequence: " <> text }
        #(Harness(..harness, out_seq: seq), list.append(types, [kind]))
      }
      Error(_) -> panic as { "unreadable frame: " <> text }
    }
  })
}

/// Replays `ops` against the driver and the model, checking every step.
fn check(ops: List(Op)) -> Nil {
  let #(final, answered) =
    list.fold(ops, #(start(), 0), fn(acc, op) {
      let #(harness, answered) = acc
      let before = harness.state
      let #(harness, expect, stale) = apply(harness, op)
      let #(harness, sent) = frames(harness)
      let got = answers(harness)
      assert got == expect.answers
        as string.inspect(#("answers", op, got, expect.answers, ops))
      assert sent == expect.frames
        as string.inspect(#("frames", op, sent, expect.frames, ops))
      case stale {
        // A timer the driver no longer armed changes nothing at all.
        True -> {
          // The test clock is set before every step, so it is not compared.
          assert driver.State(..harness.state, clock: before.clock) == before
            as string.inspect(#("stale", op, ops))
        }
        False -> Nil
      }
      #(harness, answered + list.length(got))
    })
  // The kernel ends whatever still waits: then every waiter has had exactly
  // one answer.
  let late = case final.model.active {
    Some(#(cell, _)) -> {
      let #(final, _, _) = apply(final, Done(cell, Finished))
      list.length(answers(final))
    }
    None -> 0
  }
  assert answered + late == list.length(final.waiters)
    as string.inspect(#("unanswered", answered, late, ops))
}

pub fn the_driver_answers_each_waiter_once_and_ignores_stale_timers_test() -> Nil {
  use ops <- albedo_property.run(
    150,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 25)),
  )
  check(ops)
}

/// A cell the kernel backgrounds stays on the driver's backstop.
pub fn a_backgrounded_cell_is_interrupted_at_its_backstop_test() -> Nil {
  check([Exec(0), Done(0, Background), BackstopFires(0, True)])
}

// Unresponsive kernels, on the test clock.

/// A process to stand in for the kernel: the driver samples it, and ends it
/// when the kernel is wedged. Its group must exist before the driver sees
/// it: the driver's kill finds no group yet, counts the kernel ended, and
/// the stand-in sleeps on. So it prints its pid from inside its new
/// session, and the substitution reads until it has let go of the output.
/// Python starts the session because macOS has no `setsid` command.
fn stand_in() -> Int {
  let assert Ok(pid) =
    os_cmd(charlist.from_string(
      "echo $(python3 -c 'import os; os.setsid(); print(os.getpid(), flush=True); null = os.open(\"/dev/null\", os.O_RDWR); os.dup2(null, 1); os.dup2(null, 2); os.execvp(\"sleep\", [\"sleep\", \"600\"])' </dev/null &)",
    ))
    |> charlist.to_string
    |> string.trim
    |> int.parse
  pid
}

/// Whether the stand-in still runs. A killed one is a zombie until init
/// reaps it, which `kill -0` still finds.
fn alive(pid: Int) -> Bool {
  case
    os_cmd(charlist.from_string(
      "ps -o stat= -p " <> int.to_string(pid) <> " 2>/dev/null",
    ))
    |> charlist.to_string
    |> string.trim
  {
    "" -> False
    "Z" <> _ -> False
    _ -> True
  }
}

/// Whether the stand-in ends. The driver's kill is sent before it halts, but
/// the OS delivers it when the process next runs, so this waits for
/// that; eunit's limit bounds a stand-in that never ends.
fn stops(pid: Int) -> Bool {
  poll.eventually(30_000, 10, fn() { !alive(pid) })
}

/// Whether the driver, ending its kernel, closed its relay: the last thing
/// it wrote there. Taking it leaves nothing for the next test.
fn closed_relay() -> Bool {
  case list.last(drain(launch.commands(process.self(), process.self()), [])) {
    Ok(launch.Close) -> True
    _ -> False
  }
}

@external(erlang, "os", "cmd")
fn os_cmd(command: charlist.Charlist) -> charlist.Charlist

/// The harness with its kernel at `pid`, sampled as having used `cpu`
/// milliseconds of CPU at each step's time.
fn sampled(harness: Harness, pid: Int, cpu: fn(Int) -> Int) -> Harness {
  let now = harness.now
  Harness(
    ..harness,
    state: driver.State(
      ..harness.state,
      target: Some(supervision.Proc(
        pid: Some(pid),
        pgid: Some(pid),
        leader: None,
        command: "",
        service: False,
        cell: None,
        started: None,
      )),
      clock: driver.Clock(..harness.state.clock, sample: fn(_) {
        process_probe.Live(Some(cpu(now)))
      }),
    ),
  )
}

/// Probe ticks every five seconds until `until`, with no pong: returns the
/// harness, or Error when the driver ended.
fn silent_until(
  harness: Harness,
  until: Int,
  pid: Int,
  cpu: fn(Int) -> Int,
) -> Result(Harness, Int) {
  case harness.now >= until {
    True -> Ok(harness)
    False -> {
      let harness =
        sampled(Harness(..harness, now: harness.now + 5000), pid, cpu)
      let state =
        driver.State(
          ..harness.state,
          clock: driver.Clock(..harness.state.clock, now: {
            let now = harness.now
            fn() { now }
          }),
        )
      case driver_owner.step(state, driver.FromTimer(driver.ProbeTick)) {
        driver.Continue(next) ->
          silent_until(Harness(..harness, state: next), until, pid, cpu)
        driver.Halt -> Error(harness.now)
      }
    }
  }
}

/// Native code computing with the interpreter held cannot send the
/// kernel's own background notice: the driver answers the waiting turn as
/// backgrounded once the cell has run past the background threshold, keeps
/// the cell to its deadline, and ends the kernel when the interrupt there
/// does not stop it.
pub fn a_kernel_spinning_in_native_code_is_backgrounded_then_held_to_its_deadline_test() -> Nil {
  let pid = stand_in()
  let reply = process.new_subject()
  let harness = start()
  let harness =
    step(
      harness,
      driver.FromCaller(driver.Execute(
        reply,
        "s/spin",
        wire.encode(wire.Execute(
          id: "s/spin",
          turn: None,
          code: "spin()",
          durable: False,
          max_edge: 0,
          text_only: True,
          media: [],
          max_fps: None,
          clip_room: 0,
          max_clip_bytes: 0,
          snapshots: False,
          cell_metrics: False,
          timeout_ms: 300_000,
        )),
        300_000,
        None,
      )),
    )
  // Full CPU across the silence: spinning.
  let full = fn(now) { now }
  let assert Ok(harness) = silent_until(harness, 55_000, pid, full)
  assert process.receive(reply, 0) == Error(Nil)
  let assert Ok(harness) = silent_until(harness, 60_000, pid, full)
  let assert Ok(Ok(answer)) = process.receive(reply, 0)
  let assert Ok(#(status, output)) =
    json.parse(answer, {
      use status <- decode.field("status", decode.string)
      use output <- decode.field("output", decode.string)
      decode.success(#(status, output))
    })
  assert status == "backgrounded"
  assert string.contains(output, "native code is holding the interpreter")
  assert string.contains(output, "deadline (300 s)")
  let assert Ok(running) = dict.get(harness.state.running, "s/spin")
  let #(harness, _) = frames(harness)
  // At its deadline the driver interrupts it, then ends what did not stop.
  let harness = Harness(..harness, now: 300_000)
  let harness =
    step(harness, driver.FromTimer(driver.Backstop("s/spin", running.timer)))
  let #(_, sent) = frames(harness)
  assert sent == ["interrupt"]
  assert alive(pid)
  let ended =
    driver_owner.step(
      harness.state,
      driver.FromTimer(driver.BackstopKill("s/spin", running.timer)),
    )
  assert ended == driver.Halt
  assert closed_relay()
  assert stops(pid)
}

/// A kernel found busy since a restart (no hello, its process still there)
/// is bounded by nothing: asleep in native code, it is ended once it has
/// been silent for the idle limit, and not before.
pub fn a_kernel_asleep_with_nothing_bounding_it_is_ended_at_the_idle_limit_test() -> Nil {
  let pid = stand_in()
  let harness = start()
  let harness =
    Harness(
      ..harness,
      state: driver.State(..harness.state, busy: True, greeted: False),
    )
  // No CPU across the silence: asleep.
  let none = fn(_) { 0 }
  let limit = wedge.idle_limit_ms()
  // The first ping goes out at 5 s and the window opens at the first miss.
  let assert Error(ended_at) = silent_until(harness, limit + 30_000, pid, none)
  assert closed_relay()
  assert ended_at >= limit + 10_000
  assert ended_at <= limit + 15_000
  assert stops(pid)
}

fn finish_cell(
  harness: Harness,
  cell: Int,
  status: Status,
) -> #(Harness, Expect, Bool) {
  let model = harness.model
  let harness =
    kernel_frame(
      harness,
      json.object([
        #("type", json.string("done")),
        #("id", json.string(cell_id(cell))),
        #("status", json.string(status_name(status))),
        #("output", json.string("")),
      ]),
    )
  let #(model, answers) = case model.active, status {
    Some(#(active, waiter)), Background if active == cell -> #(
      Model(..model, active: None, running: set.insert(model.running, cell)),
      [#(waiter, Result("backgrounded"))],
    )
    Some(#(active, waiter)), _ if active == cell -> #(
      Model(..model, active: None, running: set.delete(model.running, cell)),
      [#(waiter, Result(status_name(status)))],
    )
    _, Background -> #(model, [])
    _, _ -> #(Model(..model, running: set.delete(model.running, cell)), [])
  }
  #(Harness(..harness, model:), Expect(answers, []), False)
}

fn receive_call(harness: Harness, call: Int) -> #(Harness, Expect, Bool) {
  let model = harness.model
  let id = "c" <> int.to_string(call)
  let harness =
    kernel_frame(
      harness,
      json.object([
        #("type", json.string("call")),
        #("id", json.string(id)),
        #("method", json.string("noop")),
        #("args", json.object([])),
      ]),
    )
  case set.contains(model.answered, call) {
    // Answered before: its reply is on its way through the outbox.
    True -> #(harness, Expect([], []), False)
    False -> {
      // The host runs on a worker, which answers through a tick.
      let assert Ok(tick) = process.receive(driver.ticks(process.self()), 2000)
      let harness = step(harness, driver.FromTimer(tick))
      #(
        Harness(
          ..harness,
          model: Model(..model, answered: set.insert(model.answered, call)),
        ),
        Expect([], ["reply"]),
        False,
      )
    }
  }
}

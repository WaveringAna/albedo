//// A human shell command's receipt reaches the model once, in the first
//// model request sent after the command finished, in the order the person
//// acted.
////
//// Defects: a receipt that finishes while a provider request is in flight
//// lands in that request (it cannot), waits for the turn's end, or never
//// reaches the model when it finished during the final reply (no follow-up
//// step); a receipt sent twice; a rejected or interrupted request that
//// consumes a receipt the model never read; a steering message reordered
//// around receipts. The model generator finishes commands before the turn,
//// while each request is held, while each tool cell runs, and after the
//// session rests, mixed with steering messages, on the in-process harness
//// with the real session, store, kernel, and shell helper. These replaced
//// the daemon scenarios in `e2e/scenarios/runtime/shell_commands_test.py`; the daemon keeps
//// the restart, crash, process-reaping, and login-shell journeys.

import albedo/commands/shell_commands
import albedo/history/history
import albedo/runtime
import albedo/session
import albedo/session/turn
import albedo/storage/mail
import albedo/support/poll
import albedo/support/turn_harness as h
import albedo_file
import albedo_model as types
import albedo_process/actor_call
import albedo_property
import albedo_sdk/history as sdk_history
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

type When {
  /// Before the person's first message, while the session rests.
  Before
  /// While the provider holds request `step`.
  DuringRequest(step: Int)
  /// While the tool cell that request `step` asked for runs.
  DuringCell(step: Int)
  /// After the turn ends, before the person's next message.
  AfterIdle
}

type Act {
  /// A shell command that prints its marker and finishes.
  Shell
  /// A message from the person to the running turn.
  Steer
}

type Case {
  /// `steps` tool-call steps, then a final text reply.
  Case(steps: Int, acts: List(#(When, Act)))
}

fn case_() -> Generator(Case) {
  use steps <- qcheck.bind(qcheck.bounded_int(0, 2))
  let request = qcheck.map(qcheck.bounded_int(0, steps), DuringRequest)
  let when = case steps {
    0 ->
      qcheck.from_generators(request, [
        qcheck.return(Before),
        qcheck.return(AfterIdle),
      ])
    _ ->
      qcheck.from_generators(request, [
        qcheck.return(Before),
        qcheck.map(qcheck.bounded_int(0, steps - 1), DuringCell),
        qcheck.return(AfterIdle),
      ])
  }
  let act =
    qcheck.from_weighted_generators(#(3, qcheck.return(Shell)), [
      #(1, qcheck.return(Steer)),
    ])
  use acts <- qcheck.map(qcheck.generic_list(
    qcheck.tuple2(when, act),
    qcheck.bounded_int(1, 4),
  ))
  // Only the turn reads steering; before it and after it a message starts
  // a turn of its own.
  Case(
    steps,
    list.map(acts, fn(entry) {
      case entry {
        #(Before, Steer) | #(AfterIdle, Steer) -> #(entry.0, Shell)
        _ -> entry
      }
    }),
  )
}

fn marker(index: Int) -> String {
  "act-" <> int.to_string(index) <> "-mark"
}

/// The command prints the marker without spelling it, so only its output
/// carries the marker.
fn command(index: Int) -> String {
  "printf '%s%s' act- " <> int.to_string(index) <> "-mark"
}

/// `reply` as a provider streams it: it opens with `Started`, the event a
/// receipt counts as delivered on.
fn opened(reply: h.Reply) -> h.Reply {
  h.Reply([types.Started("response"), ..reply.events], reply.ending)
}

fn held(reply: h.Reply, reached: Subject(Subject(Nil))) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = opened(reply)
  h.Reply(events, h.Waits(reached, turn))
}

/// A cell that touches `started`, then waits until `release` exists.
fn gated_cell(dir: String, step: Int) -> String {
  let name = dir <> "/cell-" <> int.to_string(step)
  "import os, time\nopen('"
  <> name
  <> "-started', 'w').close()\nwhile not os.path.exists('"
  <> name
  <> "-release'):\n    time.sleep(0.02)"
}

fn await_file(path: String, remaining: Int) -> Nil {
  case poll.eventually(remaining, 20, fn() { is_file(path) }) {
    True -> Nil
    False -> panic as { "never appeared: " <> path }
  }
}

/// Run command `index` to its end. While a turn runs, its receipt waits in
/// the inbox; a resting session writes it into the transcript at once.
fn shell(harness: h.Harness, index: Int) -> String {
  let id = h.uuid_v7()
  let assert Ok(_) =
    session.start_shell_command(harness.session, id, command(index))
  await_end(harness, id, 20_000)
  id
}

fn await_end(harness: h.Harness, id: String, remaining: Int) -> Nil {
  let outcome =
    poll.until(remaining, 20, fn() {
      let assert Ok(found) =
        shell_commands.read(runtime.ledger(harness.host), harness.id, id)
      case found.status {
        shell_commands.Running -> Error(Nil)
        status -> Ok(status)
      }
    })
  case outcome {
    Ok(shell_commands.Completed) -> Nil
    Ok(status) ->
      panic as {
        "shell command ended " <> shell_commands.status_name(status) <> " late"
      }
    Error(Nil) -> panic as "shell command ended running late"
  }
}

fn turn_requests(harness: h.Harness) -> List(String) {
  h.requests(harness)
  |> list.filter(fn(request) { !h.is_title(request) })
  |> list.map(fn(request: types.Request) { string.inspect(request.input) })
}

fn steering(index: Int) -> String {
  "steer " <> marker(index)
}

/// Act `index` now, and note how many requests were sent before it: the
/// next one is the first that may carry it.
fn act(
  harness: h.Harness,
  index: Int,
  act: Act,
) -> #(Int, Int, Option(String)) {
  let before = list.length(turn_requests(harness))
  case act {
    Shell -> #(index, before, Some(shell(harness, index)))
    Steer -> {
      let _ = h.say(harness, steering(index))
      #(index, before, None)
    }
  }
}

pub fn receipts_reach_the_first_request_after_they_finish_test_() -> albedo_property.Timed {
  use <- albedo_property.within(240)
  use case_ <- albedo_property.run(6, case_())
  let reached = process.new_subject()
  let harness = h.start([], [])
  let gates = harness.workspace
  queue_replies(harness, case_.steps, gates, reached)
  let indexed = list.index_map(case_.acts, fn(entry, i) { #(i, entry) })
  let at = fn(when) {
    list.filter_map(indexed, fn(entry) {
      let #(index, #(at, what)) = entry
      case at == when {
        True -> Ok(act(harness, index, what))
        False -> Error(Nil)
      }
    })
  }
  let done = at(Before)
  let _ = h.say(harness, "start the turn")
  let done =
    upto(case_.steps + 1)
    |> list.fold(done, fn(done, step) {
      let assert Ok(release) = process.receive(reached, 20_000)
      let done = list.append(done, at(DuringRequest(step)))
      process.send(release, Nil)
      case step < case_.steps {
        False -> done
        True -> {
          let cell = gates <> "/cell-" <> int.to_string(step)
          await_file(cell <> "-started", 20_000)
          let done = list.append(done, at(DuringCell(step)))
          let assert Ok(Nil) =
            albedo_file.write_private(cell <> "-release", <<>>)
          done
        }
      }
    })
  h.idle(harness, 20_000)
  let done = list.append(done, at(AfterIdle))
  case list.any(case_.acts, fn(entry) { entry.0 == AfterIdle }) {
    True -> {
      let _ = h.say(harness, "read what the shell printed")
      h.idle(harness, 20_000)
    }
    False -> Nil
  }
  let requests = turn_requests(harness)
  check_request_order(requests, done)
  check_delivered_receipts(harness, done)
  h.stop(harness)
}

fn queue_replies(
  harness: h.Harness,
  steps: Int,
  gates: String,
  reached: Subject(Subject(Nil)),
) -> Nil {
  h.push(
    harness,
    list.flatten([
      upto(steps)
        |> list.map(fn(step) {
          held(
            h.python("call" <> int.to_string(step), gated_cell(gates, step)),
            reached,
          )
        }),
      [held(h.text("final answer"), reached)],
      list.repeat(opened(h.text("follow-up")), 10),
    ]),
  )
}

fn check_request_order(
  requests: List(String),
  done: List(#(Int, Int, a)),
) -> Nil {
  // Each act first appears in the first request sent after it, once.
  list.each(done, fn(entry) {
    let #(index, before, _) = entry
    let mark = marker(index)
    let first =
      list.index_fold(requests, None, fn(found, sent, i) {
        case found, string.contains(sent, mark) {
          None, True -> Some(i)
          _, _ -> found
        }
      })
    assert first == Some(before)
    let assert Ok(sent) = list.drop(requests, before) |> list.first
    assert list.length(string.split(sent, mark)) == 2
  })
  // Acts that first reach the same request keep the order they were made.
  list.each(list.window_by_2(done), fn(pair) {
    let #(#(a, before_a, _), #(b, before_b, _)) = pair
    case before_a == before_b {
      False -> Nil
      True -> {
        let assert Ok(sent) = list.drop(requests, before_a) |> list.first
        let assert [prefix, ..] = string.split(sent, marker(b))
        assert string.contains(prefix, marker(a))
      }
    }
  })
}

fn check_delivered_receipts(
  harness: h.Harness,
  done: List(#(Int, a, Option(String))),
) -> Nil {
  // Every receipt is delivered and kept in the transcript once.
  let kept = list.map(h.transcript(harness), h.describe)
  list.each(done, fn(entry) {
    case entry {
      #(index, _, Some(id)) -> {
        let assert Ok(found) =
          shell_commands.read(runtime.ledger(harness.host), harness.id, id)
        assert found.delivery == shell_commands.Delivered
        assert found.history_seq != None
        assert list.count(kept, fn(text) {
            string.contains(text, marker(index))
          })
          == 1
      }
      _ -> Nil
    }
  })
}

/// An exclusive turn leaves the inbox for the next turn. The first 64
/// notes fill the idle attachment batch, so the opening commit attaches the
/// shell receipt. A stale pending receipt prevents the session from unloading.
pub fn a_receipt_in_the_opening_commit_leaves_the_pending_list_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let reached = process.new_subject()
  let harness =
    h.start([held(h.text("first"), reached), opened(h.text("second"))], [])
  let _ = h.say_from(harness, "exclusive turn", turn.Acp)
  let assert Ok(release) = process.receive(reached, 20_000)
  let ledger = runtime.ledger(harness.host)
  let note = input.note(harness.id, "test", "attached", "attached")
  list.each(upto(64), fn(_) {
    assert mail.post_input(ledger, input.Input(..note, delivery: letter.Attach))
      == Ok(True)
  })
  let id = shell(harness, 1)
  let _ = h.say(harness, steering(2))
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let done = [#(1, 1, Some(id)), #(2, 1, None)]
  check_request_order(turn_requests(harness), done)
  check_delivered_receipts(harness, done)
  let assert Ok(capture) = session.capture(harness.session)
  assert capture.shell_commands == []
  assert actor_call.try_call(harness.session, 30_000, session.Unload)
    == Ok(True)
  h.stop(harness)
}

pub fn a_rejected_request_leaves_its_receipt_for_the_next_test() -> Nil {
  let harness =
    h.start(
      [
        h.Reply(
          [],
          h.Fails(types.Refused(
            types.Rejected,
            Some(400),
            "rejected on purpose",
          )),
        ),
        opened(h.text("accepted")),
      ],
      [],
    )
  let id = shell(harness, 1)
  let _ = h.say(harness, "read that receipt")
  h.idle(harness, 20_000)
  let assert Ok(found) =
    shell_commands.read(runtime.ledger(harness.host), harness.id, id)
  assert found.delivery == shell_commands.Pending
  let _ = h.say(harness, "try again")
  h.idle(harness, 20_000)
  let assert [_, sent] = turn_requests(harness)
  assert list.length(string.split(sent, marker(1))) == 2
  let assert Ok(found) =
    shell_commands.read(runtime.ledger(harness.host), harness.id, id)
  assert found.delivery == shell_commands.Delivered
  h.stop(harness)
}

pub fn an_interrupted_turn_keeps_its_receipt_without_waking_the_model_test() -> Nil {
  let harness =
    h.start([h.Reply([], h.Hangs(process.new_subject())), h.text("later")], [])
  let _ = h.say(harness, "hold this request")
  await_requests(harness, 1, 20_000)
  let id = shell(harness, 2)
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  // A receipt's post-commit notification can follow the first idle read.
  store.query(runtime.ledger(harness.host), fn(_) { Nil })
  h.idle(harness, 20_000)
  assert list.length(turn_requests(harness)) == 1
  let assert Ok(found) =
    shell_commands.read(runtime.ledger(harness.host), harness.id, id)
  assert found.delivery == shell_commands.Pending
  assert found.history_seq != None
  h.stop(harness)
}

fn await_requests(harness: h.Harness, count: Int, remaining: Int) -> Nil {
  case
    poll.eventually(remaining, 20, fn() {
      list.length(turn_requests(harness)) >= count
    })
  {
    True -> Nil
    False -> panic as "the provider was never asked"
  }
}

pub fn retries_of_one_command_run_it_once_and_a_changed_command_conflicts_test() -> Nil {
  let harness = h.start([], [])
  let id = h.uuid_v7()
  let effect = harness.workspace <> "/effect"
  let line = "printf x >> " <> effect
  let me = process.new_subject()
  upto(6)
  |> list.each(fn(_) {
    process.spawn(fn() {
      process.send(me, session.start_shell_command(harness.session, id, line))
    })
  })
  upto(6)
  |> list.each(fn(_) {
    let assert Ok(Ok(started)) = process.receive(me, 10_000)
    assert started.id == id
  })
  await_end(harness, id, 20_000)
  assert albedo_file.read(effect) == Ok(<<"x">>)
  let assert Error(_) =
    session.start_shell_command(harness.session, id, line <> "; printf more")
  // Running a command starts no turn.
  assert turn_requests(harness) == []
  h.stop(harness)
}

pub fn a_bang_in_a_message_or_an_answer_runs_nothing_test() -> Nil {
  let harness = h.start([], [])
  let made = harness.workspace <> "/from-assistant"
  let said = harness.workspace <> "/from-person"
  h.push(harness, [h.text("!touch " <> made)])
  let _ = h.say(harness, "!touch " <> said)
  h.idle(harness, 20_000)
  // nolint: albedo_test_sleep -- Settle window verifying bang-prefixed prompt executes no shell command.
  process.sleep(200)
  assert !is_file(made)
  assert !is_file(said)
  assert list.length(turn_requests(harness)) == 1
  h.stop(harness)
}

/// Output pages read back the whole capture, never split a scalar, and
/// carry no terminal controls.
pub fn output_pages_concatenate_to_the_capture_test() -> Nil {
  let harness = h.start([], [])
  let visible = string.repeat("α🌙z", 12)
  let id = h.uuid_v7()
  // Octal escapes keep the controls out of the command's own text.
  let line = "printf '%s\\033]52;c;Zm9v\\007\\033(Bend' '" <> visible <> "'"
  let assert Ok(_) = session.start_shell_command(harness.session, id, line)
  await_end(harness, id, 20_000)
  let expected = visible <> "end"
  let ledger = runtime.ledger(harness.host)
  let assert Ok(found) = shell_commands.read(ledger, harness.id, id)
  assert found.output_bytes == string.code_unit_size(expected)
  assert !found.truncated
  list.each([4, 5, 6, 7, 64], fn(limit) {
    let pages = read_pages(ledger, harness.id, id, 0, limit, [])
    list.each(pages, fn(page) {
      assert string.code_unit_size(page) <= limit
    })
    assert string.concat(pages) == expected
  })
  // An offset inside a scalar is not a page boundary.
  let assert Error(_) = shell_commands.output(ledger, harness.id, id, 1, 16)
  h.stop(harness)
}

fn read_pages(
  ledger: store.Store,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  pages: List(String),
) -> List(String) {
  let assert Ok(#(text, next)) =
    shell_commands.output(ledger, session, id, offset, limit)
  let pages = [text, ..pages]
  case next {
    None -> list.reverse(pages)
    Some(next) -> {
      assert next == offset + string.code_unit_size(text)
      assert next > offset
      read_pages(ledger, session, id, next, limit, pages)
    }
  }
}

pub fn a_large_capture_is_bounded_and_its_end_stays_readable_test() -> Nil {
  let harness = h.start([opened(h.text("seen"))], [])
  let id = h.uuid_v7()
  let line =
    "head -c " <> int.to_string(17 * 1024 * 1024) <> " /dev/zero | tr '\\0' x"
  let assert Ok(_) = session.start_shell_command(harness.session, id, line)
  await_end(harness, id, 20_000)
  let ledger = runtime.ledger(harness.host)
  let assert Ok(found) = shell_commands.read(ledger, harness.id, id)
  assert found.truncated
  assert found.output_bytes == 16 * 1024 * 1024
  assert string.code_unit_size(found.output) <= 65_536
  assert shell_commands.output(
      ledger,
      harness.id,
      id,
      found.output_bytes - 32,
      64,
    )
    == Ok(#(string.repeat("x", 32), None))
  let _ = h.say(harness, "inspect the output")
  h.idle(harness, 20_000)
  let assert [sent] = turn_requests(harness)
  assert !string.contains(sent, string.repeat("x", 20_000))
  assert string.contains(sent, "truncated")
  h.stop(harness)
}

/// 0 through `n - 1`.
fn upto(n: Int) -> List(Int) {
  list.repeat(Nil, n) |> list.index_map(fn(_, i) { i })
}

pub fn a_fork_keeps_a_pending_receipt_and_delivers_it_once_test() -> Nil {
  let harness =
    h.start(
      [h.Reply([], h.Fails(types.Refused(types.Rejected, Some(400), "no")))],
      [],
    )
  let id = shell(harness, 3)
  let _ = h.say(harness, "a checkpoint after the receipt")
  h.idle(harness, 20_000)
  let assert Ok(checkpoint) =
    h.transcript(harness)
    |> list.filter_map(fn(entry) {
      case entry.input, entry.source {
        types.User(text), Some(source) ->
          case string.contains(text, "a checkpoint") {
            True -> Ok(source.seq)
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    })
    |> list.last
  let ledger = runtime.ledger(harness.host)
  let branch_id = harness.id <> "-branch"
  let assert Ok(_) =
    history.fork(
      ledger,
      runtime.followers(harness.host),
      harness.id,
      branch_id,
      checkpoint,
    )
  let assert Ok(copied) = shell_commands.read(ledger, branch_id, id)
  assert copied.delivery == shell_commands.Pending
  let assert Ok(info) = sdk_history.get(storage.host(ledger), branch_id)
  let assert Ok(worker) = session.start(harness.host, info, harness.home)
  let branch = h.Harness(..harness, id: branch_id, session: worker)
  h.push(branch, [opened(h.text("fork accepted"))])
  let _ = h.say(branch, "read the forked receipt")
  h.idle(branch, 20_000)
  let assert Ok(sent) = turn_requests(harness) |> list.last
  assert list.length(string.split(sent, marker(3))) == 2
  let assert Ok(copied) = shell_commands.read(ledger, branch_id, id)
  assert copied.delivery == shell_commands.Delivered
  let assert Ok(source) = shell_commands.read(ledger, harness.id, id)
  assert source.delivery == shell_commands.Pending
  session.close(worker)
  h.stop(harness)
}

/// A capture that cannot be stored ends the command, failed, and stops its
/// process instead of letting it run on unrecorded.
pub fn a_capture_storage_failure_stops_the_command_test() -> Nil {
  let harness = h.start([], [])
  let ledger = runtime.ledger(harness.host)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.run(
        "CREATE TRIGGER capture_failure BEFORE UPDATE OF output_bytes ON shell_commands BEGIN SELECT RAISE(ABORT, 'simulated capture failure'); END",
        on: db,
        with: [],
      )
    })
  let pid_file = harness.workspace <> "/pid"
  let id = h.uuid_v7()
  let line = "sh -c 'echo $$ > pid; echo capture; exec sleep 120'"
  let assert Ok(_) = session.start_shell_command(harness.session, id, line)
  let found = await_status(harness, id, 20_000)
  assert found.status == shell_commands.Failed
  assert found.error != None
  let assert Ok(pid) = albedo_file.read(pid_file)
  let assert Ok(pid) = bit_array.to_string(pid)
  await_gone(string.trim(pid), 10_000)
  assert turn_requests(harness) == []
  h.stop(harness)
}

fn await_status(
  harness: h.Harness,
  id: String,
  remaining: Int,
) -> shell_commands.Command {
  let found =
    poll.until(remaining, 20, fn() {
      let assert Ok(found) =
        shell_commands.read(runtime.ledger(harness.host), harness.id, id)
      case found.status {
        shell_commands.Running -> Error(Nil)
        _ -> Ok(found)
      }
    })
  case found {
    Ok(command) -> command
    Error(Nil) -> panic as "the command never ended"
  }
}

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

type Charlist

@external(erlang, "unicode", "characters_to_list")
fn to_charlist(text: String) -> Charlist

@external(erlang, "unicode", "characters_to_binary")
fn from_charlist(text: Charlist) -> String

fn await_gone(pid: String, remaining: Int) -> Nil {
  let gone =
    poll.eventually(remaining, 50, fn() {
      let alive =
        from_charlist(
          os_cmd(to_charlist("kill -0 " <> pid <> " 2>/dev/null && echo alive")),
        )
      !string.contains(alive, "alive")
    })
  case gone {
    True -> Nil
    False -> panic as "the command outlived its failed capture"
  }
}

/// More receipts than the 32 a session lists as pending at once all reach
/// one request and are all acknowledged.
pub fn every_idle_receipt_is_sent_once_and_acknowledged_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let harness = h.start([opened(h.text("read them all"))], [])
  let ids = upto(33) |> list.map(fn(index) { #(index, shell(harness, index)) })
  let _ = h.say(harness, "read the receipts")
  h.idle(harness, 20_000)
  let assert [sent] = turn_requests(harness)
  let ledger = runtime.ledger(harness.host)
  list.each(ids, fn(entry) {
    assert list.length(string.split(sent, marker(entry.0) <> "\\n")) == 2
    let assert Ok(found) = shell_commands.read(ledger, harness.id, entry.1)
    assert found.delivery == shell_commands.Delivered
  })
  h.stop(harness)
}

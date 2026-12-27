//// Mail that arrives while its recipient's turn runs is read: by that turn
//// at a later step, or by another turn once the session rests.
////
//// Defect: a lost wakeup. A letter stored after the running turn last
//// drained its inbox, but before the session rests, stays unread until
//// something else wakes the session (the CI failure at 94ffee228, where a
//// child's result posted near the end of its parent's turn was never read).
//// The generator places letters of several kinds while the provider waits at
//// each step of a turn of up to three steps, inside the held commit of the
//// turn's end, and after the session rests, on the in-process harness.
//// Afterwards nothing may wait unread and each letter is read exactly once.

import albedo/records/storage/mail
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/turn_harness as h
import albedo/support/writer_step
import albedo_property
import albedo_property/poll
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/letter as mail_value
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

type When {
  /// While the provider holds step `step`'s reply.
  DuringStep(step: Int)
  /// While the store's writer holds the commit of the turn's end.
  InFinish
  /// Inside the turn's last `Stopping` hook: after the turn drained its
  /// inbox for the last time, before it ends.
  InStopping
  /// While the writer holds the post that forwards the turn's last words to
  /// a requester it never answered (only when the turn owes a reply).
  InForward
  /// Once the session rests.
  AfterIdle
}

type Case {
  /// `owed`: the turn opens with a request from another session, which it
  /// never answers, so its end forwards its last words there.
  Case(steps: Int, owed: Bool, letters: List(#(When, mail_value.Kind)))
}

fn kind() -> Generator(mail_value.Kind) {
  qcheck.from_generators(qcheck.return(mail_value.Message), [
    qcheck.return(mail_value.Answer(False)),
    qcheck.return(mail_value.Answer(True)),
    qcheck.return(mail_value.RequestLetter),
  ])
}

fn case_() -> Generator(Case) {
  use #(steps, owed) <- qcheck.bind(qcheck.tuple2(
    qcheck.bounded_int(0, 2),
    qcheck.bool(),
  ))
  let when =
    qcheck.from_weighted_generators(
      #(3, qcheck.map(qcheck.bounded_int(0, steps), DuringStep)),
      [
        #(2, qcheck.return(InFinish)),
        #(2, qcheck.return(InStopping)),
        #(
          case owed {
            True -> 2
            False -> 0
          },
          qcheck.return(InForward),
        ),
        #(1, qcheck.return(AfterIdle)),
      ],
    )
  use letters <- qcheck.map(qcheck.generic_list(
    qcheck.tuple2(when, kind()),
    qcheck.bounded_int(1, 4),
  ))
  Case(steps, owed, letters)
}

/// `reply` held until the test releases it.
fn held(reply: h.Reply, reached: Subject(Subject(Nil))) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = reply
  h.Reply(events, h.Waits(reached, turn))
}

fn letters_of(case_: Case) -> List(#(Int, #(When, mail_value.Kind))) {
  list.index_map(case_.letters, fn(letter, i) { #(i, letter) })
}

fn post_all(
  harness: h.Harness,
  letters: List(#(Int, #(When, mail_value.Kind))),
  when: When,
) -> Nil {
  list.each(letters, fn(entry) {
    let #(index, #(at, kind)) = entry
    case at == when {
      True -> post(harness, index, kind)
      False -> Nil
    }
  })
}

fn body(index: Int) -> String {
  "letter number " <> int.to_string(index) <> " arrives"
}

fn post(harness: h.Harness, index: Int, kind: mail_value.Kind) -> Nil {
  let assert Ok(_) =
    mail.post(
      runtime.ledger(harness.host),
      mail.new_id(),
      harness.id,
      None,
      "outside",
      kind,
      body(index),
    )
  Nil
}

/// Post `when`'s letters from another process and wait until they queue
/// behind the held writer.
fn behind_gate(
  gate: writer_step.Gate,
  harness: h.Harness,
  letters: List(#(Int, #(When, mail_value.Kind))),
  when: When,
) -> Nil {
  case list.any(letters, fn(entry) { entry.1.0 == when }) {
    False -> Nil
    True -> {
      process.spawn(fn() { post_all(harness, letters, when) })
      assert writer_step.queued(gate, "-post/") == "queued"
    }
  }
}

/// Idle with nothing unread, or a panic naming what still waits.
fn settle(harness: h.Harness, remaining: Int) -> Nil {
  // A wake already sent may still be on its way to the actor.
  let done =
    poll.eventually(remaining, 50, fn() {
      h.idle(harness, 20_000)
      let assert Ok(waiting) =
        mail.queued(runtime.ledger(harness.host), harness.id)
      waiting == []
    })
  case done {
    True -> Nil
    False -> {
      let assert Ok(waiting) =
        mail.queued(runtime.ledger(harness.host), harness.id)
      panic as {
        "the session rests with unread mail: "
        <> string.inspect(list.map(waiting, fn(row) { row.letter.body }))
      }
    }
  }
}

type Once {
  /// The work the first `Stopping` hook runs.
  Arm(fn() -> Nil)
  Ask(reply: Subject(fn() -> Nil))
}

/// A hook that runs, on the first `Stopping`, the work the test armed.
fn stopping_poster(pending: Subject(Once)) -> extension.Extension {
  extension.Extension(
    "stopping-poster",
    "posts letters from inside a Stopping hook",
    [],
    [
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Stopping(..) -> {
            let run = process.call(pending, 5000, Ask)
            run()
            hook.proceed
          }
          _ -> hook.proceed
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn once() -> Subject(Once) {
  let ready = process.new_subject()
  process.spawn(fn() {
    let inbox = process.new_subject()
    process.send(ready, inbox)
    serve_once(inbox, None)
  })
  let assert Ok(inbox) = process.receive(ready, 5000)
  inbox
}

fn serve_once(inbox: Subject(Once), armed: Option(fn() -> Nil)) -> Nil {
  case process.receive_forever(inbox) {
    Arm(work) -> serve_once(inbox, Some(work))
    Ask(reply) -> {
      process.send(reply, option.unwrap(armed, fn() { Nil }))
      serve_once(inbox, None)
    }
  }
}

pub fn mail_that_arrives_during_a_turn_is_always_read_test() -> Nil {
  use case_ <- albedo_property.run(8, case_())
  read_once(case_)
}

/// A letter posted after the turn's last inbox drain, with no other letter
/// to start a later turn, is read only through the queue start that follows
/// the turn's end. The property rarely generates it alone: any letter posted
/// earlier starts a second turn, which reads the late one too. Shrunk from
/// the property at ALBEDO_PROPERTY_CASES=300.
pub fn a_letter_posted_after_the_last_drain_is_read_test() -> Nil {
  read_once(Case(0, False, [#(InStopping, mail_value.Answer(True))]))
}

/// Runs `case_` and checks that afterwards nothing waits unread and each
/// letter was read exactly once.
fn read_once(case_: Case) -> Nil {
  let reached = process.new_subject()
  let pending = once()
  let steps =
    list.repeat(Nil, case_.steps)
    |> list.index_map(fn(_, i) {
      held(h.python("c" <> int.to_string(i), "pass"), reached)
    })
  let harness =
    h.start(
      list.flatten([
        steps,
        [held(h.text("done"), reached)],
        list.repeat(h.text("read it"), 12),
      ]),
      [stopping_poster(pending)],
    )
  process.send(
    pending,
    Arm(fn() { post_all(harness, letters_of(case_), InStopping) }),
  )
  let letters = letters_of(case_)
  let at = fn(when) { list.any(case_.letters, fn(letter) { letter.0 == when }) }
  let hold = at(InFinish) || at(InForward)
  case case_.owed {
    False -> {
      let _ = h.say(harness, "go")
      Nil
    }
    True -> {
      session_fixture.create(
        harness.host,
        "requester-session",
        harness.workspace,
      )
      let assert Ok(_) =
        mail.post(
          runtime.ledger(harness.host),
          mail.new_id(),
          harness.id,
          Some("requester-session"),
          "requester",
          mail_value.RequestLetter,
          "please answer",
        )
      Nil
    }
  }
  release_steps(harness, case_, letters, reached, hold, at)
  h.idle(harness, 20_000)
  post_all(harness, letters, AfterIdle)
  settle(harness, 5000)
  // A turn that never answered its requester forwarded its last words.
  check_forward(harness, case_.owed)
  let kept = list.map(h.transcript(harness), h.describe)
  list.each(letters, fn(entry) {
    let read =
      list.count(kept, fn(entry_text) {
        string.contains(entry_text, body(entry.0))
      })
    assert read == 1
  })
  h.stop(harness)
}

fn release_steps(
  harness: h.Harness,
  case_: Case,
  letters: List(#(Int, #(When, mail_value.Kind))),
  reached: Subject(Subject(Nil)),
  hold: Bool,
  at: fn(When) -> Bool,
) -> List(Nil) {
  list.repeat(Nil, case_.steps + 1)
  |> list.index_map(fn(_, step) {
    let assert Ok(release) = process.receive(reached, 20_000)
    post_all(harness, letters, DuringStep(step))
    case step == case_.steps && hold {
      False -> process.send(release, Nil)
      True -> {
        // Hold the writer, let the last reply through, and post behind the
        // gate while the turn's end, then its forward, wait to commit.
        let gate = writer_step.start(runtime.ledger(harness.host))
        process.send(release, Nil)
        assert writer_step.hold_before(gate, "-finish_turn/") == "held"
        behind_gate(gate, harness, letters, InFinish)
        case at(InForward) {
          True -> {
            assert writer_step.hold_before(gate, "-answer_parent/") == "held"
            behind_gate(gate, harness, letters, InForward)
          }
          False -> Nil
        }
        assert writer_step.release(gate) == "released"
        Nil
      }
    }
  })
}

fn check_forward(harness: h.Harness, owed: Bool) -> Nil {
  case owed {
    True -> {
      let assert Ok(forwarded) =
        mail.queued(runtime.ledger(harness.host), "requester-session")
      assert list.any(forwarded, fn(row) {
        row.letter.kind == mail_value.Answer(unreviewed: True)
      })
    }
    False -> Nil
  }
}

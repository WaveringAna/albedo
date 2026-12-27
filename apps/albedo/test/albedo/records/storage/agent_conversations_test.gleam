//// The conversation an agent holds for each session, replayed as saves and
//// forgets against a dictionary: a session reads back its latest, with how
//// far it read and how full it was, and never another session's.

import albedo/records/storage/sessions/agent_conversations.{
  Context, Conversation,
}
import albedo/runtime
import albedo/session/session_fixture
import albedo_property
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck

type Step {
  Save(session: String, conversation: agent_conversations.Conversation)
  Forget(session: String)
}

const sessions = ["a", "b", "c"]

fn session() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("b"),
    qcheck.return("c"),
  ])
}

fn steps() -> qcheck.Generator(List(Step)) {
  // Zero stands for a figure no turn recorded.
  let known = fn(figure) {
    case figure {
      0 -> None
      figure -> Some(figure)
    }
  }
  let conversation =
    qcheck.map5(
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(0, 3),
      qcheck.bounded_int(0, 3),
      qcheck.bounded_int(0, 3),
      qcheck.bounded_int(0, 3),
      fn(profile, id, token, through, used) {
        Conversation(
          "profile-" <> int.to_string(profile),
          "conversation-" <> int.to_string(id),
          "token-" <> int.to_string(token),
          known(through),
          option.map(known(used), Context(_, 1000)),
        )
      },
    )
  albedo_property.sequence(
    [
      #(3, qcheck.map2(session(), conversation, Save)),
      #(1, qcheck.map(session(), Forget)),
    ],
    0,
    12,
  )
}

pub fn a_session_reads_back_its_latest_conversation_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  list.each(sessions, session_fixture.create(host, _, "/tmp"))
  let ledger = runtime.ledger(host)
  albedo_property.run(30, steps(), fn(steps) {
    list.each(sessions, fn(session) {
      let assert Ok(Nil) = agent_conversations.forget(ledger, session)
    })
    list.fold(steps, dict.new(), fn(model, step) {
      let model = case step {
        Save(session, conversation) -> {
          let assert Ok(Nil) =
            agent_conversations.save(ledger, session, conversation)
          dict.insert(model, session, conversation)
        }
        Forget(session) -> {
          let assert Ok(Nil) = agent_conversations.forget(ledger, session)
          dict.delete(model, session)
        }
      }
      list.each(sessions, fn(session) {
        assert agent_conversations.load(ledger, session)
          == Ok(option.from_result(dict.get(model, session)))
      })
      model
    })
    Nil
  })
  runtime.stop(host)
}

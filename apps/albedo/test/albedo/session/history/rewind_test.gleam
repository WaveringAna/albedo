//// Rewinding a session in place (`session.rewind`): the whole conversation
//// is copied into an archived session, the live one is cut back to before a
//// user message, and the next turn sends only what is left.
////
//// Defects: an archive missing rows the cut removed; a cut that keeps a row
//// at or after the checkpoint, or loses one before it; a next request that
//// still carries removed text, or a tool call kept without its output (or
//// an output without its call), which providers refuse; a session actor
//// that cannot start again on what is left; an external agent's
//// conversation kept after the cut, which still holds what was removed.
//// Generated conversations of
//// plain turns and tool rounds, cut at any of their user messages, run on
//// the in-process harness: the real session actor, store and model loop
//// with a scripted provider. The tool rounds name a tool the model was not
//// offered, so they need no kernel.

import albedo/records/history/conversation
import albedo/records/storage/sessions/agent_conversations.{Conversation}
import albedo/runtime
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import qcheck
import sqlight

pub fn a_rewind_archives_everything_and_cuts_before_the_message_test_() -> albedo_property.Timed {
  use <- albedo_property.within(180)
  use #(turns, cut) <- albedo_property.run(
    6,
    qcheck.bind(
      qcheck.generic_list(qcheck.bool(), qcheck.bounded_int(1, 4)),
      fn(turns) {
        qcheck.map(qcheck.bounded_int(0, list.length(turns) - 1), fn(cut) {
          #(turns, cut)
        })
      },
    ),
  )
  let replies =
    list.index_map(turns, fn(tool, index) {
      case tool {
        True -> [
          h.call(call(index), "nowhere", "print(1)"),
          h.text(answer(index)),
        ]
        False -> [h.text(answer(index))]
      }
    })
    |> list.flatten
  let harness = h.start(replies, [])
  list.index_map(turns, fn(_, index) {
    let _ = h.say(harness, message(index))
    h.idle(harness, 30_000)
  })
  let original = list.map(h.transcript(harness), h.describe)
  let ledger = runtime.ledger(harness.host)
  let assert Ok(users) =
    store_fixture.read(
      ledger,
      "SELECT seq FROM transcript WHERE session=? AND row_class='user' ORDER BY seq",
      [sqlight.text(harness.id)],
      decode.field(0, decode.int, decode.success),
    )
  assert list.length(users) == list.length(turns)
  let assert Ok(checkpoint) = list.drop(users, cut) |> list.first
  let assert Ok(Nil) =
    agent_conversations.save(
      ledger,
      harness.id,
      Conversation("agent", "conv", "token", None, None),
    )
  let archive = h.uuid_v7()
  let assert Ok(rewound) =
    session.rewind(harness.session, archive, checkpoint, None)
  assert rewound.archive_id == archive

  // The archive keeps every row; the live session keeps exactly those
  // before the cut message.
  let assert Ok(archived) = conversation.load_entries(ledger, archive)
  assert list.map(archived, h.describe) == original
  assert agent_conversations.load(ledger, harness.id) == Ok(None)
  assert agent_conversations.load(ledger, archive) == Ok(None)
  let harness = h.reopen(harness)
  let kept = before_message(original, message(cut))
  assert list.map(h.transcript(harness), h.describe) == kept

  let request = check_next_request(harness, turns, cut)
  check_replayed_calls(request.input, turns, cut)
  h.stop(harness)
}

fn check_next_request(
  harness: h.Harness,
  turns: List(Bool),
  cut: Int,
) -> types.Request {
  // The next turn sends what is left, each kept call with its output.
  h.push(harness, [h.text("after")])
  let _ = h.say(harness, "after the rewind")
  h.idle(harness, 30_000)
  let assert Ok(request) = list.last(h.requests(harness))
  let sent = string.inspect(request.input)
  list.index_map(turns, fn(tool, index) {
    let present = string.contains(sent, message(index))
    assert present == { index < cut }
    case tool {
      True -> {
        assert string.contains(sent, call(index)) == { index < cut }
      }
      False -> Nil
    }
  })
  request
}

fn check_replayed_calls(
  inputs: List(types.Input),
  turns: List(Bool),
  cut: Int,
) -> Nil {
  let outputs =
    list.filter_map(inputs, fn(input) {
      case input {
        types.ToolOutput(call_id:, ..) -> Ok(call_id)
        _ -> Error(Nil)
      }
    })
  let calls =
    list.index_map(turns, fn(tool, index) { #(tool, index) })
    |> list.filter_map(fn(turn) {
      case turn {
        #(True, index) if index < cut -> Ok(call(index))
        _ -> Error(Nil)
      }
    })
  assert outputs == calls
  list.each(outputs, fn(id) {
    let replayed =
      list.any(inputs, fn(input) {
        case input {
          types.Replay(_) -> string.contains(string.inspect(input), id)
          _ -> False
        }
      })
    assert replayed
  })
}

/// The descriptions of `entries` before the user row holding `marker`.
fn before_message(entries: List(String), marker: String) -> List(String) {
  list.take_while(entries, fn(entry) {
    !{ string.starts_with(entry, "User(") && string.contains(entry, marker) }
  })
}

fn message(index: Int) -> String {
  "message-" <> int.to_string(index) <> "-zq"
}

fn answer(index: Int) -> String {
  "answer-" <> int.to_string(index) <> "-zq"
}

fn call(index: Int) -> String {
  "call-" <> int.to_string(index) <> "-zq"
}

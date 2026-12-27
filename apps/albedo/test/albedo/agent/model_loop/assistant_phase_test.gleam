//// An assistant row's phase: text a reply sends before its tool calls is
//// commentary and the reply that ends the turn is final, unless a Responses
//// message labels its own phase, which wins and is replayed unchanged.
////
//// Defects: every assistant row marked final (or none marked), a provider's
//// own label overruled by the position rule, a tool call or result given a
//// phase, and a replayed message whose phase was rewritten. The turn runs on
//// the in-process harness with a real kernel.

import albedo/support/turn_harness as h
import albedo_model as types
import albedo_sdk/message_content
import gleam/dynamic
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

fn message(
  id: String,
  body: String,
  phase: Option(String),
) -> types.ReplayItem {
  let label = case phase {
    Some(phase) -> [#(dynamic.string("phase"), dynamic.string(phase))]
    None -> []
  }
  types.replay_item(
    types.Responses,
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("message")),
      #(dynamic.string("id"), dynamic.string(id)),
      #(dynamic.string("role"), dynamic.string("assistant")),
      #(
        dynamic.string("content"),
        dynamic.list([
          dynamic.properties([
            #(dynamic.string("type"), dynamic.string("output_text")),
            #(dynamic.string("text"), dynamic.string(body)),
          ]),
        ]),
      ),
      ..label
    ]),
  )
}

/// A reply that says `said` and then calls python, as one turn.
fn says_then_calls(said: types.ReplayItem) -> h.Reply {
  let arguments = json.to_string(json.object([#("code", json.string("1 + 1"))]))
  let call =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("function_call")),
        #(dynamic.string("id"), dynamic.string("fc_phase")),
        #(dynamic.string("call_id"), dynamic.string("phase-call")),
        #(dynamic.string("name"), dynamic.string("python")),
        #(dynamic.string("arguments"), dynamic.string(arguments)),
      ]),
    )
  h.Reply(
    [
      types.TextDelta(0, 0, message_content.output_text(said)),
      types.ArgumentsDelta(1, "python", arguments),
    ],
    h.Ends(types.Turn(
      response_id: None,
      output: [said, call],
      tool_calls: [types.ToolCall("phase-call", "python", arguments)],
      usage: None,
      finish: types.ToolCalls,
      thought_ms: None,
      call_indices: [#("phase-call", 1)],
      thread: None,
    )),
  )
}

/// A reply that ends the turn with `said`.
fn ends_with(said: types.ReplayItem) -> h.Reply {
  h.Reply(
    [types.TextDelta(0, 0, message_content.output_text(said))],
    h.Ends(types.Turn(..h.text_turn(""), output: [said])),
  )
}

/// Each transcript row with assistant text as `#(text, phase)`, and the
/// phases of every other row.
fn phases(
  harness: h.Harness,
) -> #(List(#(String, Option(String))), List(Option(String))) {
  let #(spoken, rest) =
    list.partition(h.transcript(harness), fn(entry) {
      message_content.visible_assistant_text(entry.input) != None
    })
  #(
    list.map(spoken, fn(entry) {
      let assert Some(text) =
        message_content.visible_assistant_text(entry.input)
      #(text, entry.phase)
    }),
    list.map(rest, fn(entry) { entry.phase }),
  )
}

fn run(replies: List(h.Reply)) -> h.Harness {
  let harness = h.start(replies, [])
  let _ = h.say(harness, "check and answer")
  h.idle(harness, 60_000)
  harness
}

pub fn text_before_tools_is_commentary_and_the_last_reply_final_test() -> Nil {
  let harness =
    run([
      says_then_calls(message("progress", "checking now", None)),
      ends_with(message("answer", "the answer", None)),
    ])
  let #(spoken, rest) = phases(harness)
  assert spoken
    == [#("checking now", Some("commentary")), #("the answer", Some("final"))]
  assert list.all(rest, fn(phase) { phase == None })
  h.stop(harness)
}

pub fn a_responses_label_wins_and_replays_unchanged_test() -> Nil {
  let progress = message("progress", "answer before tool", Some("final_answer"))
  let harness =
    run([
      says_then_calls(progress),
      ends_with(message("answer", "last note", Some("commentary"))),
    ])
  let #(spoken, rest) = phases(harness)
  assert spoken
    == [
      #("answer before tool", Some("final")),
      #("last note", Some("commentary")),
    ]
  assert list.all(rest, fn(phase) { phase == None })
  let assert [_, second] =
    h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
  assert list.contains(second.input, types.Replay(progress))
  h.stop(harness)
}

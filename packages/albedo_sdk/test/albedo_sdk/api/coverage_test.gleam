//// `compaction.coverage` against generated conversations read four ways: as
//// Chat Completions items; as the Responses items another provider reads
//// the same rows as (reasoning, a message, and one item per call); as plain
//// assistant text where a projection turned reasoning and a message into
//// it; and after a compaction elided the images of the tool outputs it
//// evicted. All four cover the same thing; a rewritten reply, call, or tool
//// result does not.
////
//// Defects: a digest of the provider's projected items, so a provider switch
//// or an elided image invalidated notes just written; one that skips tool
//// results or reply text, so a rewritten one still matched.

import albedo_model as types
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/image_codec
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

/// One unit: a question, the reply's text, and its calls, each answered
/// with text and perhaps a picture.
type Unit {
  Unit(
    question: String,
    thinking: Option(String),
    reply: Option(String),
    calls: List(#(String, Bool)),
  )
}

fn unit_gen() -> Generator(Unit) {
  use question <- qcheck.bind(
    qcheck.from_generators(qcheck.return("why?"), [
      qcheck.return("how?"),
      qcheck.return("what now?"),
    ]),
  )
  use thinking <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [qcheck.return(Some("hmm"))]),
  )
  use reply <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some("looking")),
      qcheck.return(Some("done")),
    ]),
  )
  use calls <- qcheck.map(qcheck.generic_list(
    qcheck.tuple2(
      qcheck.from_generators(qcheck.return("ls"), [qcheck.return("ok")]),
      qcheck.bool(),
    ),
    qcheck.bounded_int(0, 2),
  ))
  Unit(question, thinking, reply, calls)
}

fn picture() -> types.Image {
  let assert Ok(image) = types.image("image/png", "iVBORw0KGgo=", 2, 2, 8)
  image
}

fn call_id(unit: Int, call: Int) -> String {
  "call_" <> int.to_string(unit) <> "_" <> int.to_string(call)
}

type Reading {
  Chat
  Split
  Plain
  Elided
}

fn read(units: List(Unit), reading: Reading) -> List(types.Input) {
  list.index_map(units, fn(unit, u) {
    let calls =
      list.index_map(unit.calls, fn(call, c) {
        let _ = call
        types.ToolCall(
          call_id(u, c),
          "python",
          "{\"cell\":" <> int.to_string(c) <> "}",
        )
      })
    let reply = case reading {
      Chat ->
        case unit.thinking, unit.reply, calls {
          None, None, [] -> []
          _, _, _ -> [chat_item(unit.thinking, unit.reply, calls)]
        }
      Split | Elided ->
        list.flatten([
          option.map(unit.thinking, responses_reasoning) |> listed,
          option.map(unit.reply, responses_message) |> listed,
          list.map(calls, responses_call),
        ])
      Plain ->
        list.flatten([
          option.map(unit.thinking, types.Assistant) |> listed,
          option.map(unit.reply, types.Assistant) |> listed,
          list.map(calls, responses_call),
        ])
    }
    let results =
      list.index_map(unit.calls, fn(call, c) {
        let #(output, pictured) = call
        case pictured, reading {
          True, Elided ->
            types.ToolOutput(
              call_id(u, c),
              image_codec.elision_marker(output),
              [],
            )
          True, _ -> types.ToolOutput(call_id(u, c), output, [picture()])
          False, _ -> types.ToolOutput(call_id(u, c), output, [])
        }
      })
    list.flatten([[types.User(unit.question)], reply, results])
  })
  |> list.flatten
}

fn chat_item(
  thinking: Option(String),
  reply: Option(String),
  calls: List(types.ToolCall),
) -> types.Input {
  let body =
    json.object([
      #("role", json.string("assistant")),
      #("reasoning_content", json.nullable(thinking, json.string)),
      #("content", json.nullable(reply, json.string)),
      #(
        "tool_calls",
        json.array(calls, fn(call) {
          json.object([
            #("id", json.string(call.id)),
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string(call.name)),
                #("arguments", json.string(call.arguments)),
              ]),
            ),
          ])
        }),
      ),
    ])
  let assert Ok(item) =
    json.parse(
      json.to_string(body),
      types.replay_decoder(types.ChatCompletions),
    )
  types.Replay(item)
}

fn responses_reasoning(text: String) -> types.Input {
  let body =
    json.object([
      #("type", json.string("reasoning")),
      #(
        "summary",
        json.preprocessed_array([
          json.object([
            #("type", json.string("summary_text")),
            #("text", json.string(text)),
          ]),
        ]),
      ),
    ])
  let assert Ok(item) =
    json.parse(json.to_string(body), types.replay_decoder(types.Responses))
  types.Replay(item)
}

fn responses_message(text: String) -> types.Input {
  let body =
    json.object([
      #("type", json.string("message")),
      #("role", json.string("assistant")),
      #(
        "content",
        json.preprocessed_array([
          json.object([
            #("type", json.string("output_text")),
            #("text", json.string(text)),
          ]),
        ]),
      ),
    ])
  let assert Ok(item) =
    json.parse(json.to_string(body), types.replay_decoder(types.Responses))
  types.Replay(item)
}

fn responses_call(call: types.ToolCall) -> types.Input {
  let body =
    json.object([
      #("type", json.string("function_call")),
      #("call_id", json.string(call.id)),
      #("name", json.string(call.name)),
      #("arguments", json.string(call.arguments)),
    ])
  let assert Ok(item) =
    json.parse(json.to_string(body), types.replay_decoder(types.Responses))
  types.Replay(item)
}

pub fn coverage_reads_the_rows_not_their_projection_property_test() -> Nil {
  use units <- albedo_property.run(
    200,
    qcheck.generic_list(unit_gen(), qcheck.bounded_int(1, 4)),
  )
  let covered = compaction.coverage(read(units, Chat))
  assert compaction.coverage(read(units, Split)) == covered
  assert compaction.coverage(read(units, Plain)) == covered
  assert compaction.coverage(read(units, Elided)) == covered

  // A rewritten reply or tool result is another history.
  let rewritten =
    list.map(units, fn(unit) {
      Unit(
        ..unit,
        reply: Some(option.unwrap(unit.reply, "") <> " again"),
        calls: list.map(unit.calls, fn(call) { #(call.0 <> "!", call.1) }),
      )
    })
  assert compaction.coverage(read(rewritten, Chat)) != covered
  let answered_otherwise = case units {
    [Unit(calls: [_, ..], ..) as first, ..rest] -> [
      Unit(
        ..first,
        calls: list.map(first.calls, fn(call) { #(call.0 <> "?", call.1) }),
      ),
      ..rest
    ]
    _ -> []
  }
  assert answered_otherwise == []
    || compaction.coverage(read(answered_otherwise, Elided)) != covered
}

fn listed(value: Option(a)) -> List(a) {
  case value {
    Some(value) -> [value]
    None -> []
  }
}

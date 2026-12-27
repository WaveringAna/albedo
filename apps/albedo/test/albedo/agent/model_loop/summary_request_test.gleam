//// A summarizer request of its own opens with a user turn, whatever slice of
//// the transcript it summarizes. A slice can start on a model's call, or on a
//// result whose call an earlier slice held; Gemini refused such a request
//// with "function call turn comes immediately after a user turn or after a
//// function response turn" (a persistent-agent merge of raw rows, 400).

import albedo/agent/model_loop/model_request
import albedo/records/history/tool_results
import albedo_gemini/request as gemini
import albedo_model as types
import albedo_model/replay
import albedo_property
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string_tree
import qcheck

fn call(id: String) -> types.Input {
  let assert Ok(item) =
    json.parse(
      json.to_string(
        replay.message(json.string(""), "", None, [
          types.ToolCall(id, "python", "{}"),
        ]),
      ),
      types.replay_decoder(types.ChatCompletions),
    )
  types.Replay(item)
}

/// `previous` and `rows` as `separate_summary` lays them out and
/// `rendered_request` pairs them.
fn paired(
  previous: Option(String),
  rows: List(types.Input),
) -> List(types.Input) {
  let opening = case previous {
    Some(text) -> [types.User(text)]
    None -> []
  }
  list.flatten([opening, rows, [types.User("close")]])
  |> tool_results.pair
}

fn sent(
  previous: Option(String),
  rows: List(types.Input),
) -> List(types.Input) {
  model_request.summary_inputs(paired(previous, rows))
}

/// The roles of the Gemini request's contents, oldest first.
fn roles(inputs: List(types.Input)) -> List(String) {
  let assert Ok(body) =
    gemini.encode_body(types.Request(
      "gemini-3-flash",
      Some("summarize"),
      inputs,
      [],
      None,
      types.defaults,
    ))
  let assert Ok(roles) =
    json.parse(
      string_tree.to_string(body),
      decode.at(["contents"], decode.list(decode.at(["role"], decode.string))),
    )
  roles
}

pub fn a_slice_opening_on_a_call_or_an_orphan_result_opens_with_the_user_test() -> Nil {
  let on_call = [call("a"), types.ToolOutput("a", "ran", [])]
  let on_orphan = [
    types.ToolOutput("gone", "ran", []),
    call("b"),
    types.ToolOutput("b", "ran", []),
  ]
  list.each([on_call, on_orphan], fn(rows) {
    list.each([None, Some("previous")], fn(previous) {
      let assert ["user", "model", "user"] = roles(sent(previous, rows))
    })
  })
}

pub fn every_slice_opens_with_the_user_and_a_user_slice_is_unchanged_test() -> Nil {
  let ids = qcheck.from_generators(qcheck.return("a"), [qcheck.return("b")])
  let row =
    qcheck.from_generators(qcheck.return(types.User("said")), [
      qcheck.return(types.Assistant("answered")),
      qcheck.map(ids, call),
      qcheck.map(ids, types.ToolOutput(_, "ran", [])),
    ])
  use #(rows, previous) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.list_from(row),
      qcheck.option_from(qcheck.return("previous")),
    ),
  )
  let inputs = sent(previous, rows)
  let assert ["user", ..] = roles(inputs)
  // Only a slice that opens on the model's turn gains the opening note.
  assert case paired(previous, rows) {
    [types.User(_), ..] as kept -> inputs == kept
    kept -> list.drop(inputs, 1) == kept
  }
}

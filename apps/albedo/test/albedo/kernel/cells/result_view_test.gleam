//// The request view of tool outputs is rendered once a turn and reused. A
//// reused view must be the text a fresh render gives, whatever changed
//// between two requests.

import albedo/kernel/execution/result_view
import albedo/kernel/execution/tool
import albedo_model as types
import albedo_property
import albedo_sdk/transcript
import gleam/dynamic
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

fn call(id: String, name: String) -> types.Input {
  types.Replay(types.replay_item(
    types.Responses,
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("function_call")),
      #(dynamic.string("call_id"), dynamic.string(id)),
      #(dynamic.string("name"), dynamic.string(name)),
      #(dynamic.string("arguments"), dynamic.string("{}")),
    ]),
  ))
}

fn result(output: String) -> String {
  json.object([
    #("cell_id", json.string("c1")),
    #("status", json.string("ok")),
    #("duration", json.float(0.25)),
    #("output", json.string(output)),
    #("value", json.string("")),
    #("truncated", json.bool(False)),
  ])
  |> json.to_string
}

fn id_gen() -> Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("b"),
    qcheck.return("c"),
  ])
}

fn input_gen() -> Generator(types.Input) {
  use id <- qcheck.bind(id_gen())
  qcheck.from_generators(qcheck.return(call(id, tool.name)), [
    qcheck.return(call(id, "shell")),
    qcheck.return(types.User("said " <> id)),
    qcheck.return(types.ToolOutput(id, result("one\n"), [])),
    qcheck.return(types.ToolOutput(id, result("two\n"), [])),
    qcheck.return(types.ToolOutput(id, "{\"error\":\"cancelled\"}", [])),
    qcheck.return(types.ToolOutput(id, "plain text", [])),
  ])
}

fn at_gen() -> Generator(Option(Int)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.return(Some(1_794_590_643_000)),
    qcheck.return(Some(1_794_590_700_000)),
  ])
}

fn entry_gen() -> Generator(transcript.Entry) {
  use #(input, at, stamped) <- qcheck.map(qcheck.tuple3(
    input_gen(),
    at_gen(),
    qcheck.bool(),
  ))
  transcript.Entry(input, at, None, None, None, None, stamped)
}

/// What a request carries when nothing is reused.
fn afresh(entries: List(transcript.Entry)) -> List(types.Input) {
  let cells =
    result_view.cell_calls(list.map(entries, fn(entry) { entry.input }))
  list.map(entries, fn(entry) {
    result_view.request_entry(
      entry.input,
      transcript.model_timestamp(entry),
      cells,
    )
  })
}

pub fn a_reused_view_is_the_text_a_fresh_render_gives_test() -> Nil {
  use histories <- albedo_property.run(
    500,
    qcheck.generic_list(
      qcheck.generic_list(entry_gen(), qcheck.bounded_int(0, 8)),
      qcheck.bounded_int(1, 5),
    ),
  )
  list.fold(histories, result_view.fresh(), fn(rendered, entries) {
    let #(inputs, rendered) = result_view.request_entries(entries, rendered)
    assert inputs == afresh(entries)
    rendered
  })
  Nil
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, Int)

fn reductions() -> Int {
  process_info(process.self(), atom.create("reductions")).1
}

/// Reusing rendered views across a growing tool loop must skip re-parsing
/// earlier cell JSON outputs rather than doing linear JSON work per step.
pub fn reusing_rendered_views_avoids_reparsing_earlier_outputs_test() -> Nil {
  let payload = string.repeat("line of cell output\n", 300)
  let make_pair = fn(i: Int) -> List(transcript.Entry) {
    let id = "cell_" <> int.to_string(i)
    let stamp = Some(1_794_590_643_000 + i * 1000)
    [
      transcript.Entry(call(id, tool.name), stamp, None, None, None, None, True),
      transcript.Entry(
        types.ToolOutput(id, result(payload), []),
        stamp,
        None,
        None,
        None,
        None,
        True,
      ),
    ]
  }
  let initial =
    int.range(from: 1, to: 201, with: [], run: fn(acc, i) { [i, ..acc] })
    |> list.reverse
    |> list.flat_map(make_pair)
  let grown = list.append(initial, make_pair(201))

  let cold_before = reductions()
  let #(_, rendered) = result_view.request_entries(initial, result_view.fresh())
  let cold = reductions() - cold_before

  let warm_before = reductions()
  let #(inputs, _) = result_view.request_entries(grown, rendered)
  let warm = reductions() - warm_before

  assert list.length(inputs) == list.length(grown)
  assert warm * 10 < cold
}

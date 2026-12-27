import albedo/agent/model_loop/history_prefix
import albedo/kernel/execution/result_view
import albedo_model as types
import albedo_property
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should
import qcheck.{type Generator}

fn entries(inputs: List(types.Input)) -> List(transcript.Entry) {
  list.index_map(inputs, fn(input, index) {
    transcript.Entry(
      input,
      None,
      None,
      None,
      Some(transcript.SourceRef("s", index + 1)),
      None,
      True,
    )
  })
}

pub fn split_counts_and_reads_the_whole_prefix_test() -> Nil {
  let whole = entries([types.User("a"), types.User("b"), types.User("cut")])
  let key = history_prefix.Key(3, "p", types.ChatCompletions, [], 0)
  let assert Ok(#(prefix, tail)) = history_prefix.split(whole, key)
  let window = history_prefix.window(prefix, fn() { Ok(whole) })
  history_prefix.count(window) |> should.equal(2)
  history_prefix.omitted(window) |> should.equal(1)
  let held = history_prefix.history(prefix, list.reverse(tail))
  assert list.length(held) == 2
  assert history_prefix.whole(window, held) |> result.is_ok
}

fn python_call(id: String) -> types.Input {
  tool_call("python", id)
}

fn tool_call(name: String, id: String) -> types.Input {
  let call =
    json.object([
      #("id", json.string(id)),
      #("type", json.string("function")),
      #(
        "function",
        json.object([
          #("name", json.string(name)),
          #("arguments", json.string("{}")),
        ]),
      ),
    ])
  let value =
    json.object([
      #("role", json.string("assistant")),
      #("content", json.string("")),
      #("tool_calls", json.preprocessed_array([call])),
    ])
  let assert Ok(item) = json.parse(json.to_string(value), decode.dynamic)
  types.Replay(types.replay_item(types.ChatCompletions, item))
}

fn tool_result(id: String, seq: Int) -> transcript.Entry {
  transcript.Entry(
    types.ToolOutput(id, "out", []),
    None,
    None,
    None,
    Some(transcript.SourceRef("s", seq)),
    None,
    True,
  )
}

pub fn a_result_after_the_cut_rendered_as_a_cell_needs_the_whole_prefix_test() -> Nil {
  let whole = [
    transcript.Entry(
      python_call("c1"),
      None,
      None,
      None,
      Some(transcript.SourceRef("s", 1)),
      None,
      True,
    ),
    transcript.Entry(
      types.User("cut"),
      None,
      None,
      None,
      Some(transcript.SourceRef("s", 2)),
      None,
      True,
    ),
  ]
  let key = history_prefix.Key(2, "p", types.ChatCompletions, [], 0)
  let assert Ok(#(prefix, _)) = history_prefix.split(whole, key)
  let window = history_prefix.window(prefix, fn() { Ok(whole) })
  history_prefix.reads_differently(window, [tool_result("c1", 2)])
  |> should.equal(Error(history_prefix.ReadsDifferently(0, Some(2))))
  let own = [
    transcript.Entry(
      python_call("c1"),
      None,
      None,
      None,
      Some(transcript.SourceRef("s", 2)),
      None,
      True,
    ),
    tool_result("c1", 3),
  ]
  history_prefix.reads_differently(window, own) |> should.equal(Ok(2))
}

type Item {
  IUser(String)
  ICall(String, String)
  IResult(String)
}

const cell_output =
  "{\"cell_id\":\"x\",\"status\":\"ok\",\"duration\":null,\"output\":\"out\",\"value\":\"\",\"truncated\":false}"

fn item_input(item: Item) -> types.Input {
  case item {
    IUser(text) -> types.User(text)
    ICall(name, id) -> tool_call(name, id)
    IResult(id) -> types.ToolOutput(id, cell_output, [])
  }
}

fn ids() -> Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("b"),
    qcheck.return("c"),
  ])
}

fn item() -> Generator(Item) {
  let user =
    qcheck.from_generators(qcheck.return("u"), [qcheck.return("v")])
    |> qcheck.map(IUser)
  let python = qcheck.map(ids(), fn(id) { ICall("python", id) })
  let other = qcheck.map(ids(), fn(id) { ICall("other", id) })
  let result = qcheck.map(ids(), IResult)
  qcheck.from_generators(user, [python, other, result])
}

fn items() -> Generator(List(Item)) {
  qcheck.generic_list(item(), qcheck.bounded_int(0, 3))
}

fn histories() -> Generator(#(List(Item), Item, List(Item))) {
  use before <- qcheck.bind(items())
  use after <- qcheck.bind(items())
  use text <- qcheck.bind(
    qcheck.from_generators(qcheck.return("cut"), [
      qcheck.return("cut two"),
    ]),
  )
  use p_id <- qcheck.bind(ids())
  use n_id <- qcheck.bind(ids())
  use stranded <- qcheck.bind(qcheck.bool())
  let before = [ICall("python", p_id), ICall("other", n_id), ..before]
  let after = [
    ICall("python", p_id),
    ICall("other", n_id),
    IResult(p_id),
    IResult(n_id),
    ..after
  ]
  let #(before, after) = case stranded {
    True -> #(
      [ICall("python", "only"), ICall("other", "only-other"), ..before],
      [IResult("only"), IResult("only-other"), ..after],
    )
    False -> #(before, after)
  }
  qcheck.return(#(before, IUser(text), after))
}

pub fn a_held_prefix_reads_what_the_whole_history_does_model_test() -> Nil {
  use #(before, cut, after) <- albedo_property.run(2000, histories())
  let all_items = list.append(before, [cut, ..after])
  let entries =
    list.index_map(all_items, fn(item, index) {
      transcript.Entry(
        item_input(item),
        None,
        None,
        None,
        Some(transcript.SourceRef("s", index + 1)),
        None,
        True,
      )
    })
  let cut_seq = list.length(before) + 1
  let key = history_prefix.Key(cut_seq, "p", types.ChatCompletions, [], 0)
  let assert Ok(#(prefix, tail)) = history_prefix.split(entries, key)
  let window = history_prefix.window(prefix, fn() { Ok(entries) })
  let held = history_prefix.history(prefix, list.reverse(tail))
  assert history_prefix.whole(window, held) == Ok(list.reverse(entries))
  let #(whole_inputs, _) =
    result_view.request_entries(entries, result_view.fresh())
  let #(tail_inputs, _) = result_view.request_entries(tail, result_view.fresh())
  let whole_tail = list.drop(whole_inputs, list.length(before))
  let differs = tail_inputs != whole_tail
  case history_prefix.reads_differently(window, list.reverse(tail)) {
    Error(_) -> {
      assert differs
        as "reads_differently refused when rendering the tail alone matches"
    }
    Ok(_) -> {
      assert !differs && tail_inputs == whole_tail
        as "reads_differently allowed a tail that renders differently"
    }
  }
}

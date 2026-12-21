//// A turn that reads only the rows from its cut stands in for the rows
//// before it with placeholders (`history_prefix`). Defects: a placeholder
//// that a request input could have matched in the whole history, a tool
//// result rendered as a cell's because of a call before the cut (or not),
//// a prefix split away from where the cut row begins, and the whole history
//// read back in the wrong order. Each shows only on histories whose inputs
//// repeat across the cut, so the inputs come from small pools, and every
//// comparison the loop makes is checked against the whole history it stands
//// in for whenever `collides` says the placeholders are safe.

import albedo/context/provider_request
import albedo/kernel/result_view
import albedo/model_loop/history_prefix
import albedo_model as types
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import qcheck.{type Generator}

type Case {
  Case(inputs: List(types.Input), stamps: List(Int), cut: Int, request: Request)
}

/// Strategy inputs ahead of a suffix of the history's newest inputs, and
/// what pairing might add after them.
type Request {
  Request(kept: List(types.Input), suffix: Int, extra: List(types.Input))
}

fn call(id: String, name: String) -> types.Input {
  let assert Ok(value) =
    json.parse(
      json.to_string(
        json.object([
          #("role", json.string("assistant")),
          #("content", json.null()),
          #(
            "tool_calls",
            json.preprocessed_array([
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
              ]),
            ]),
          ),
        ]),
      ),
      decode.dynamic,
    )
  types.Replay(types.replay_item(types.ChatCompletions, value))
}

fn input() -> Generator(types.Input) {
  let id =
    qcheck.bounded_int(0, 9) |> qcheck.map(fn(n) { "c" <> int.to_string(n) })
  qcheck.from_generators(qcheck.map(text(), types.User), [
    qcheck.map(text(), types.Assistant),
    qcheck.map2(id, output(), fn(id, text) { types.ToolOutput(id, text, []) }),
    qcheck.map(id, call(_, "python")),
    qcheck.map(id, call(_, "other")),
  ])
}

/// A tool result, which reads differently when a python call has its id.
fn output() -> Generator(String) {
  qcheck.from_generators(text(), [
    qcheck.return(
      "{\"cell_id\":\"cell\",\"status\":\"ok\",\"duration\":null,\"output\":\"hi\",\"value\":\"\",\"truncated\":false}",
    ),
  ])
}

/// Few enough that inputs repeat across the cut now and then.
fn text() -> Generator(String) {
  qcheck.bounded_int(0, 24) |> qcheck.map(int.to_string)
}

fn case_() -> Generator(Case) {
  use before <- qcheck.bind(qcheck.generic_list(
    input(),
    qcheck.bounded_int(1, 8),
  ))
  use opening <- qcheck.bind(text())
  use after <- qcheck.bind(qcheck.generic_list(
    input(),
    qcheck.bounded_int(0, 6),
  ))
  // Rows are seqs 1.., one input each; the cut row is a user message.
  let inputs = list.flatten([before, [types.User(opening)], after])
  let count = list.length(inputs)
  use stamps <- qcheck.bind(qcheck.fixed_length_list_from(
    qcheck.bounded_int(0, 2),
    count,
  ))
  use kept <- qcheck.bind(qcheck.generic_list(
    qcheck.from_generators(input(), [qcheck.return(types.User("memory"))]),
    qcheck.bounded_int(0, 3),
  ))
  use suffix <- qcheck.bind(qcheck.bounded_int(0, list.length(after) + 3))
  use extra <- qcheck.map(qcheck.generic_list(input(), qcheck.bounded_int(0, 1)))
  Case(inputs, stamps, list.length(before) + 1, Request(kept, suffix, extra))
}

fn entries(
  inputs: List(types.Input),
  stamps: List(Int),
) -> List(transcript.Entry) {
  list.zip(inputs, stamps)
  |> list.index_map(fn(pair, index) {
    transcript.Entry(
      pair.0,
      Some(pair.1),
      Some("p"),
      None,
      Some(transcript.SourceRef("s", index + 1)),
      None,
      False,
    )
  })
}

fn inputs_of(entries: List(transcript.Entry)) -> List(types.Input) {
  list.map(entries, fn(entry) { entry.input })
}

fn rendered(entries: List(transcript.Entry)) -> List(types.Input) {
  provider_request.request_entries(
    entries,
    types.any_images,
    result_view.fresh(),
  ).0
}

pub fn placeholders_change_nothing_the_loop_computes_model_test() -> Nil {
  use Case(inputs, stamps, cut, request) <- albedo_property.run(2000, case_())
  let Request(kept, suffix, extra) = request
  agrees(
    entries(inputs, stamps),
    cut,
    list.flatten([kept, list.drop(inputs, list.length(inputs) - suffix), extra]),
  )
}

/// A reply before the cut whose fingerprint a user message's shares is
/// still a match to read whole for, not a user row to read in.
pub fn a_reply_sharing_a_user_fingerprint_still_matches_test() -> Nil {
  let inputs = [
    types.User("136953"),
    types.Assistant("497"),
    types.User("other"),
    types.User("task"),
    types.Assistant("done"),
  ]
  agrees(entries(inputs, [0, 0, 0, 0, 0]), 4, [
    types.Assistant("497"),
    types.User("task"),
    types.Assistant("done"),
  ])
}

/// A message that reads like a placeholder matches none of the inputs the
/// placeholders stand for.
pub fn a_message_like_a_placeholder_matches_nothing_before_the_cut_test() -> Nil {
  let inputs = [
    types.User("first"),
    types.Assistant("reply"),
    types.User("second"),
    types.User("task"),
    types.Assistant("done"),
  ]
  agrees(entries(inputs, [0, 0, 0, 0, 0]), 4, [
    types.User("\u{0}albedo: an input before this turn's cut\u{0}"),
    types.User("first"),
    types.User("task"),
    types.Assistant("done"),
  ])
}

/// Different probes may ask for overlapping sets of old messages. They must
/// match the same rows as a full read, fetching each missing row only once.
pub fn overlapping_user_matches_read_each_row_once_model_test() -> Nil {
  let a = types.User("a")
  let b = types.User("b")
  let last = types.User("last")
  let whole = entries([a, b, a, last, types.User("cut")], [1, 2, 3, 4, 5])
  let key = history_prefix.Key(5, "p", types.ChatCompletions, [], 0)
  let assert Ok(#(prefix, tail)) = history_prefix.split(whole, key)
  let held = history_prefix.history(prefix, tail)
  let probe =
    qcheck.generic_list(
      qcheck.from_generators(qcheck.return(a), [
        qcheck.return(b),
        qcheck.return(last),
      ]),
      qcheck.bounded_int(0, 5),
    )
  use probes <- albedo_property.run(
    100,
    qcheck.generic_list(probe, qcheck.bounded_int(1, 5)),
  )
  let reads = process.new_subject()
  let window =
    history_prefix.window(
      prefix,
      fn(seqs) {
        list.try_map(seqs, fn(seq) {
          process.send(reads, seq)
          list.drop(whole, seq - 1)
          |> list.first
          |> result.replace_error("bad row")
        })
      },
      fn() { Error("unexpected whole read") },
    )
  use <- history_prefix.with_reads(Some(window))
  list.each(probes, fn(items) {
    let assert Ok(history_prefix.Matched(exact)) =
      history_prefix.exact(window, held, items)
    assert provider_request.match_entries(list.reverse(exact), items)
      == provider_request.match_entries(whole, items)
  })
  let wanted = list.flatten(probes)
  let expected =
    list.filter_map(list.take(whole, 3), fn(entry) {
      let assert Some(source) = entry.source
      case list.contains(wanted, entry.input) {
        True -> Ok(source.seq)
        False -> Error(Nil)
      }
    })
  let actual =
    list.map(expected, fn(_) {
      let assert Ok(seq) = process.receive(reads, 0)
      seq
    })
  assert list.sort(actual, int.compare) == expected
  assert process.receive(reads, 0) == Error(Nil)
}

/// What the loop computes of `shown` over the history held at `cut` is what
/// it computes over the `whole` history, whenever `exact` lets it hold.
fn agrees(
  whole: List(transcript.Entry),
  cut: Int,
  shown: List(types.Input),
) -> Nil {
  let key = history_prefix.Key(cut, "p", types.ChatCompletions, [], 0)
  let assert Ok(#(prefix, tail)) = history_prefix.split(whole, key)
  assert list.length(tail) == list.length(whole) - cut + 1
  let rows = fn(seqs) {
    Ok(
      list.filter_map(seqs, fn(seq) {
        list.find(whole, fn(entry) {
          entry.source == Some(transcript.SourceRef("s", seq))
        })
      }),
    )
  }
  let window = history_prefix.window(prefix, rows, fn() { Ok(whole) })
  let held = history_prefix.history(prefix, list.reverse(tail))
  assert list.length(held) == list.length(whole)
  assert history_prefix.whole(window, held) == Ok(list.reverse(whole))
  case history_prefix.exact(window, held, shown) {
    Ok(history_prefix.ReadWhole(..)) -> Nil
    Error(_) -> panic as "reading rows from memory fails"
    Ok(history_prefix.Matched(exact)) -> {
      let held = list.reverse(exact)
      let inputs = inputs_of(whole)
      assert compaction.common_suffix(inputs_of(held), shown)
        == compaction.common_suffix(inputs, shown)
      let matched = provider_request.match_entries(held, shown)
      assert matched == provider_request.match_entries(whole, shown)
      // The loop reads the whole history when a request's rendered end
      // reaches into the placeholders; short of that, they agree.
      let request = rendered(matched)
      let held_suffix = compaction.common_suffix(rendered(held), request)
      let whole_suffix = compaction.common_suffix(rendered(whole), request)
      assert list.length(held) - held_suffix < history_prefix.count(window)
        || held_suffix == whole_suffix
      assert list.drop(rendered(held), cut - 1)
        == list.drop(rendered(whole), cut - 1)
    }
  }
}

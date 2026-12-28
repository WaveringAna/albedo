//// An in-band memory obeys the session's compaction policy and the turn's
//// output limit, as a summary the fold writes from rows does.

import albedo_ext_persistent_agent/extension
import albedo_ext_persistent_agent/forming
import albedo_lcm/graph
import albedo_model as types
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/compaction_prompt.{Augment, Policy, ReplaceSystem}
import albedo_sdk/transcript
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck

pub fn a_memory_follows_the_policy_and_the_turns_output_limit_test() -> Nil {
  let policy =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(qcheck.non_empty_string(), fn(text) {
        Some(Policy(Augment, text))
      }),
      qcheck.map(qcheck.non_empty_string(), fn(text) {
        Some(Policy(ReplaceSystem, text))
      }),
    ])
  use #(text, policy, sent, limit) <- albedo_property.run(
    200,
    qcheck.tuple4(
      qcheck.string(),
      policy,
      qcheck.option_from(qcheck.bounded_int(1, 40_000)),
      qcheck.bounded_int(1, 40_000),
    ),
  )
  let asked = forming.instructions(text, policy)
  assert case policy, asked {
    None, _ -> asked == Some(text)
    Some(Policy(Augment, custom)), Some(asked) ->
      string.starts_with(asked, text) && string.ends_with(asked, custom)
    Some(Policy(Augment, _)), None -> False
    Some(Policy(ReplaceSystem, _)), _ -> asked == None
  }
  let cap = compaction.output_cap(sent, limit)
  assert cap <= limit
  assert case sent {
    Some(sent) -> cap <= sent && { cap == limit || cap == sent }
    None -> cap == limit
  }
}

/// Pending memories chain across gaps left by other sessions writing between
/// this session's transcript rows, and stop at the first gap within this
/// session's own rows or once a memory starts past `last`.
pub fn chained_follows_sessions_own_rows_across_foreign_gaps_test() -> Nil {
  let gaps = qcheck.fixed_length_list_from(qcheck.bounded_int(1, 5), 6)
  let split = qcheck.bounded_int(1, 5)
  let break_second = qcheck.bool()
  let last_index = qcheck.bounded_int(0, 5)
  use #(gaps, split, break_second, last_index) <- albedo_property.run(
    200,
    qcheck.tuple4(gaps, split, break_second, last_index),
  )
  let #(_, seqs) =
    list.map_fold(gaps, 0, fn(prev, gap) {
      let seq = prev + gap
      #(seq, seq)
    })
  let rows =
    list.map(seqs, fn(seq) {
      transcript.SourcedEntry(
        source: transcript.SourceRef(session: "s", seq:),
        entry: transcript.Entry(
          input: types.User("m"),
          timestamp: None,
          provider: None,
          thought_ms: None,
          source: None,
          phase: None,
          stamped: False,
        ),
      )
    })
  let assert Ok(first_seq) = list.first(seqs)
  let assert Ok(split_end) = list.drop(seqs, split - 1) |> list.first
  let assert Ok(second_start) = list.drop(seqs, split) |> list.first
  let assert Ok(final_seq) = list.last(seqs)
  let assert Ok(last) = list.drop(seqs, last_index) |> list.first
  // A live-imported legacy memory may start at `after + 1` in the foreign gap
  // immediately before the session's next row (`first_seq`), while a start
  // past `second_start` skips an own row and must break the chain.
  let legacy_first = case first_seq > 1 {
    True -> 1
    False -> first_seq
  }
  let second_first = case break_second {
    True -> second_start + 1
    False -> second_start
  }
  let m1 = graph.Pending(1, first_seq, split_end, "one", False, None)
  let m1_legacy = graph.Pending(1, legacy_first, split_end, "one", False, None)
  let m2 = graph.Pending(2, second_first, final_seq, "two", False, None)
  let history_rows =
    row.history(
      list.map(rows, fn(item) {
        transcript.Entry(..item.entry, source: Some(item.source))
      }),
    )
    |> result.unwrap([])
  let next = fn(after) {
    case list.find(seqs, fn(seq) { seq > after }) {
      Ok(seq) -> Ok(Some(seq))
      Error(_) -> Ok(None)
    }
  }
  let got = extension.chained([m1, m2], 0, history_rows, last, next)
  let got_legacy =
    extension.chained([m1_legacy, m2], 0, history_rows, last, next)
  let expected = case first_seq <= last {
    False -> []
    True ->
      case !break_second && second_start <= last {
        True -> [m1, m2]
        False -> [m1]
      }
  }
  let expected_legacy = case first_seq <= last {
    False -> []
    True ->
      case !break_second && second_start <= last {
        True -> [m1_legacy, m2]
        False -> [m1_legacy]
      }
  }
  assert got == Ok(expected)
  assert got_legacy == Ok(expected_legacy)
}

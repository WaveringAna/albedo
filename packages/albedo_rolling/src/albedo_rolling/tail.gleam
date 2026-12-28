//// Rolling and snapcompact share a verbatim tail. Only when no whole turn
//// can leave it do they fold completed tool steps within the last turn.

import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row.{type Row}
import albedo_sdk/message_content
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

pub type Split {
  Split(evicted: List(Row), rest: List(Row), step_budget: Option(Int))
}

pub fn split(rows: List(Row), budget: Int, sizing: compaction.Sizing) -> Split {
  // Both splits price the same rows. Read their billed costs just once.
  let costs = sizing.rows(rows)
  let priced = compaction.Sizing(..sizing, rows: fn(_) { costs })
  let #(evicted, kept) = compaction.split_sized_rows(rows, budget, priced)
  let whole = Split(evicted, kept, None)
  use <- bool.guard(
    evicted != [] || size.total_tokens(size.total(costs)) <= budget,
    whole,
  )
  let steps =
    compaction.split_steps(list.zip(rows, costs), fn(item) { row.input(item.0) })
  let tail =
    compaction.keep_tail(list.reverse(steps), 1, Some(budget), fn(step) {
      list.fold(step, 0, fn(sum, item) { sum + size.tokens(item.1) })
    })
  let count = list.length(rows) - list.length(list.flatten(tail))
  let #(evicted, rest) = list.split(rows, count)
  case list.last(evicted) |> result.map(row.input) {
    Ok(types.ToolOutput(..)) ->
      case paired(rest) {
        True -> Split(evicted, rest, Some(budget))
        False -> whole
      }
    _ -> whole
  }
}

/// A crash can leave a call with no result. It can leave with the prefix,
/// but a result we keep must still have its call.
fn paired(rest: List(Row)) -> Bool {
  use step <- list.all(compaction.split_steps(rest, row.input))
  let inputs = compaction.row_inputs(step)
  let calls =
    list.flat_map(inputs, message_content.calls)
    |> list.map(fn(call) { call.id })
    |> set.from_list
  list.all(outputs(inputs), set.contains(calls, _))
}

fn outputs(inputs: List(types.Input)) -> List(String) {
  list.filter_map(inputs, fn(input) {
    case input {
      types.ToolOutput(id, _, _) -> Ok(id)
      _ -> Error(Nil)
    }
  })
}

fn latest_user(rows: List(Row)) -> List(Row) {
  list.reverse(rows)
  |> list.find(fn(item) { compaction.is_user(row.input(item)) })
  |> result.map(list.wrap)
  |> result.unwrap([])
}

/// Save whether the task fit at fold time. A new size estimate on reload
/// must not move it into or out of the cached prefix.
pub fn cut_of(
  evicted: List(Row),
  split: Split,
  sizing: compaction.Sizing,
) -> compaction.Cut {
  let inputs = compaction.row_inputs(evicted)
  case split.step_budget {
    None -> compaction.cut_of(inputs)
    Some(budget) -> {
      let user = latest_user(evicted)
      let tag = case
        user != [] && size.total_tokens(size.total(sizing.rows(user))) <= budget
      {
        True -> "task"
        False -> "step"
      }
      step_cut(inputs, tag)
    }
  }
}

pub fn task(cut: compaction.Cut, evicted: List(Row)) -> List(Row) {
  case string.starts_with(cut.fingerprint, "task:") {
    True -> latest_user(evicted)
    False -> []
  }
}

/// Protocol changes can merge assistant rows but preserve result IDs in
/// order. The ordinal locates the split even when an ID occurs twice.
fn step_cut(inputs: List(types.Input), tag: String) -> compaction.Cut {
  let cut = compaction.cut_of(inputs)
  let ids = outputs(inputs)
  let digest = compaction.fingerprint(#(tag, cut.fingerprint, ids))
  compaction.Cut(
    cut.users,
    tag <> ":" <> int.to_string(list.length(ids)) <> ":" <> digest,
  )
}

pub fn resume(
  rows: List(Row),
  cut: compaction.Cut,
) -> Result(#(List(Row), List(Row)), Nil) {
  case string.split(cut.fingerprint, ":") {
    [tag, count, _] if tag == "step" || tag == "task" -> {
      use count <- result.try(int.parse(count))
      use <- bool.guard(count <= 0, Error(Nil))
      use #(prefix, rest) <- result.try(after_output(rows, count, []))
      case step_cut(compaction.row_inputs(prefix), tag) == cut && paired(rest) {
        True -> Ok(#(prefix, rest))
        False -> Error(Nil)
      }
    }
    _ -> {
      use #(evicted, _) <- result.map(compaction.resume(
        compaction.row_inputs(rows),
        cut,
      ))
      list.split(rows, list.length(evicted))
    }
  }
}

fn after_output(
  rows: List(Row),
  remaining: Int,
  prefix: List(Row),
) -> Result(#(List(Row), List(Row)), Nil) {
  case rows {
    [] -> Error(Nil)
    [first, ..rest] ->
      case remaining, row.input(first) {
        0, types.Replay(_) | 0, types.Assistant(_) ->
          Ok(#(list.reverse(prefix), rows))
        0, _ -> Error(Nil)
        _, types.ToolOutput(..) ->
          after_output(rest, remaining - 1, [first, ..prefix])
        _, _ -> after_output(rest, remaining, [first, ..prefix])
      }
  }
}

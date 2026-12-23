//// Where tool results sit in a transcript: right after the calls they answer.

import albedo_model as types
import albedo_sdk/message_content
import albedo_sdk/transcript
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/order

/// Scan state: each row's sort key, index and block (newest first; -1 for a
/// row that is not a provider item), the block of consecutive provider items
/// being read and whether only its results have followed it, the block each
/// call belongs to, and each block's last row.
type Scan {
  Scan(
    keys: List(#(Int, Int, Int)),
    block: Int,
    in_block: Bool,
    in_run: Bool,
    owners: Dict(String, Int),
    run_end: Dict(Int, Int),
  )
}

/// `items` in chronological order, with every tool result that other rows
/// separated from its call moved to the end of that call's results. History
/// already in order comes back unchanged.
pub fn settle(items: List(a), input: fn(a) -> types.Input) -> List(a) {
  case settle_blocks(items, input) {
    #(False, _) -> items
    #(True, settled) -> list.map(settled, fn(pair) { pair.0 })
  }
}

/// Whether settling `items` moves any, and the settled items, each provider
/// item with its block and every other row with -1.
fn settle_blocks(
  items: List(a),
  input: fn(a) -> types.Input,
) -> #(Bool, List(#(a, Int))) {
  let scan =
    list.index_fold(
      items,
      Scan([], -1, False, False, dict.new(), dict.new()),
      fn(scan, item, index) { step(scan, input(item), index) },
    )
  let keyed = list.zip(list.reverse(scan.keys), items)
  case list.all(scan.keys, fn(key) { key.0 == 2 * key.1 }) {
    True -> #(False, list.map(keyed, fn(pair) { #(pair.1, pair.0.2) }))
    False -> #(
      True,
      keyed
        |> list.sort(fn(a, b) {
          let #(#(key_a, index_a, _), _) = a
          let #(#(key_b, index_b, _), _) = b
          int.compare(key_a, key_b)
          |> order.break_tie(int.compare(index_a, index_b))
        })
        |> list.map(fn(pair) { #(pair.1, pair.0.2) }),
    )
  }
}

/// The call ids the tool results in `inputs` answer.
pub fn answered(inputs: List(types.Input)) -> List(String) {
  list.filter_map(inputs, fn(input) {
    case input {
      types.ToolOutput(id, _, _) -> Ok(id)
      _ -> Error(Nil)
    }
  })
}

/// Settled `entries`, each slot keeping its saved source, and the moves as
/// (from, to) seqs that make the saved transcript match.
pub fn settle_entries(
  entries: List(transcript.Entry),
) -> #(List(transcript.Entry), List(#(Int, Int))) {
  let settled = settle(entries, fn(entry) { entry.input })
  // `settle` hands back the list itself when nothing moves.
  use <- bool.guard(settled == entries, #(entries, []))
  let pairs = list.zip(entries, settled)
  let placed =
    list.map(pairs, fn(pair) {
      transcript.Entry(..pair.1, source: { pair.0 }.source)
    })
  let moves =
    list.filter_map(pairs, fn(pair) {
      case { pair.1 }.source, { pair.0 }.source {
        Some(from), Some(to) if from.seq != to.seq -> Ok(#(from.seq, to.seq))
        _, _ -> Error(Nil)
      }
    })
  #(placed, moves)
}

/// A row keeps key `2 * index`; a late result takes the odd key just after
/// the last row of its call's block and results, so the sort moves it there.
/// The row it leaves still separates the provider items around it: they came
/// from different responses.
fn step(scan: Scan, input: types.Input, index: Int) -> Scan {
  let kept = [#(2 * index, index, -1), ..scan.keys]
  case input {
    types.Replay(_) -> {
      let block = case scan.in_block {
        True -> scan.block
        False -> index
      }
      let kept = [#(2 * index, index, block), ..scan.keys]
      let owners =
        list.fold(message_content.calls(input), scan.owners, fn(owners, call) {
          dict.insert(owners, call.id, block)
        })
      Scan(
        keys: kept,
        block:,
        in_block: True,
        in_run: True,
        owners:,
        run_end: dict.insert(scan.run_end, block, index),
      )
    }
    types.ToolOutput(id, _, _) -> place_result(scan, id, kept, index)
    _ -> Scan(..scan, keys: kept, in_block: False, in_run: False)
  }
}

/// `scan` after the result of call `id`; `kept` leaves it where it is.
fn place_result(
  scan: Scan,
  id: String,
  kept: List(#(Int, Int, Int)),
  index: Int,
) -> Scan {
  case dict.get(scan.owners, id) {
    Ok(block) if block == scan.block && scan.in_run ->
      in_place(scan, kept, index)
    Ok(block) ->
      case dict.get(scan.run_end, block) {
        Ok(end) ->
          Scan(
            ..scan,
            keys: [#(2 * end + 1, index, -1), ..scan.keys],
            in_block: False,
          )
        Error(_) -> Scan(..scan, keys: kept)
      }
    // A commit settles from the call it answers, so the block's earlier
    // calls are out of sight and their results still sit in its run.
    Error(_) if scan.in_run -> in_place(scan, kept, index)
    Error(_) -> Scan(..scan, keys: kept, in_block: False)
  }
}

/// `scan` after a result that directly follows the current block's run.
fn in_place(scan: Scan, keys: List(#(Int, Int, Int)), index: Int) -> Scan {
  Scan(
    ..scan,
    keys:,
    in_block: False,
    run_end: dict.insert(scan.run_end, scan.block, index),
  )
}

/// The calls in `inputs` that no following tool result has answered yet.
pub fn unanswered(inputs: List(types.Input)) -> List(types.ToolCall) {
  list.fold(inputs, [], still_open)
  |> list.reverse
}

/// `pending`, newest first, after the next chronological input: the calls it
/// makes are open and the result it carries closes its call.
fn still_open(
  pending: List(types.ToolCall),
  input: types.Input,
) -> List(types.ToolCall) {
  case input {
    types.Replay(_) ->
      list.fold(message_content.calls(input), pending, fn(pending, call) {
        [
          call,
          ..list.filter(pending, fn(open: types.ToolCall) { open.id != call.id })
        ]
      })
    types.ToolOutput(id, _, _) ->
      list.filter(pending, fn(open: types.ToolCall) { open.id != id })
    _ -> pending
  }
}

/// The result a request carries for a call whose output nothing carries.
pub const unpaired_result = "interrupted, no output"

/// Pairing state: the request so far (newest first), the calls of the block
/// being read that no result answered yet, and that block, or -1.
type Pair {
  Pair(items: List(types.Input), pending: List(String), block: Int)
}

/// `inputs` in chronological order, paired for a request: every call a
/// provider block makes carries its tool result immediately after the block
/// that made it. A late result moves there, a call no result answers gets
/// `unpaired_result`, and results whose call nothing in that block carries —
/// dropped by a projection, or a second answer to one call — stay out of the
/// request: providers reject a tool_use without its tool_result and a
/// tool_result without its tool_use alike. Pairing per block keeps every
/// turn's result even when two turns reuse a call id. A block is one run of
/// provider items as the transcript saved them: a result that moves away
/// still separates the responses either side of it.
pub fn pair(inputs: List(types.Input)) -> List(types.Input) {
  let paired =
    settle_blocks(inputs, fn(input) { input }).1
    |> list.fold(Pair([], [], -1), pair_step)
  flush_unpaired(paired.items, paired.pending)
  |> list.reverse
}

fn pair_step(state: Pair, row: #(types.Input, Int)) -> Pair {
  let #(input, block) = row
  case input {
    types.Replay(_) -> {
      let #(items, pending) = case state.block == block {
        True -> #(state.items, state.pending)
        False -> #(flush_unpaired(state.items, state.pending), [])
      }
      let pending =
        list.fold(message_content.calls(input), pending, fn(acc, call) {
          case list.contains(acc, call.id) {
            True -> acc
            False -> list.append(acc, [call.id])
          }
        })
      Pair([input, ..items], pending, block)
    }
    types.ToolOutput(id, _, _) ->
      case list.contains(state.pending, id) {
        True ->
          Pair(
            [input, ..state.items],
            list.filter(state.pending, fn(open) { open != id }),
            -1,
          )
        False -> Pair(..state, block: -1)
      }
    _ -> Pair([input, ..flush_unpaired(state.items, state.pending)], [], -1)
  }
}

fn flush_unpaired(
  items: List(types.Input),
  pending: List(String),
) -> List(types.Input) {
  list.fold(pending, items, fn(acc, id) {
    [types.ToolOutput(id, unpaired_result, []), ..acc]
  })
}

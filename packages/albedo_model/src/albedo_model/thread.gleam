//// Sending a request over a conversation the provider keeps (`types.Thread`).
//// The caller always hands over the whole input. A wire that can continue
//// sends the end of it, and all of it again when the provider refuses.

import albedo_model as types
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The effective thread mode and the items to send in chronological order,
/// from `items`, newest first: a continuation sends what follows the last
/// assistant item. Without one there is no safe point to split the history.
pub fn select(
  thread: Option(types.Thread),
  items: List(item),
  is_assistant: fn(item) -> Bool,
) -> #(Option(types.Thread), List(item)) {
  case thread {
    Some(types.ContinueThread(_)) -> suffix(thread, items, [], is_assistant)
    _ -> #(thread, list.reverse(items))
  }
}

fn suffix(
  thread: Option(types.Thread),
  remaining: List(item),
  selected: List(item),
  is_assistant: fn(item) -> Bool,
) -> #(Option(types.Thread), List(item)) {
  case remaining {
    [] -> #(Some(types.StartThread), selected)
    [item, ..rest] ->
      case is_assistant(item) {
        True -> #(thread, selected)
        False -> suffix(thread, rest, [item, ..selected], is_assistant)
      }
  }
}

/// Whether `input` is the model's own words or calls, which a continued
/// conversation already holds.
pub fn said_by_the_model(input: types.Input) -> Bool {
  case input {
    types.Assistant(_) | types.Replay(_) -> True
    types.User(_) | types.UserImage(..) | types.ToolOutput(..) -> False
  }
}

/// Replay a refused continuation as a create, and a refused create without
/// a thread. `send` answers no turn when the provider refused the thread, and
/// reports its encoded mode: a continuation without an encoded assistant
/// message may already have sent a create. `refused` hears each refused mode.
/// The turn names a thread only when the request that answered sent one.
pub fn exchange(
  mode: Option(types.Thread),
  refused: fn(types.Thread) -> Nil,
  send: fn(Option(types.Thread)) ->
    Result(#(Option(types.Thread), Option(types.Turn)), types.Error),
) -> Result(types.Turn, types.Error) {
  use #(sent, turn) <- result.try(send(mode))
  case turn, mode, sent {
    Some(turn), _, _ ->
      Ok(
        types.Turn(
          ..turn,
          thread: option.then(sent, fn(_) { turn.response_id }),
        ),
      )
    None, Some(types.ContinueThread(_)), Some(types.ContinueThread(_) as thread)
    -> {
      refused(thread)
      exchange(Some(types.StartThread), refused, send)
    }
    None, Some(_), Some(types.StartThread as thread) -> {
      refused(thread)
      exchange(None, refused, send)
    }
    None, _, _ -> Error(types.UnexpectedEnd)
  }
}

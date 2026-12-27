//// Who may set the window `/compact-at` compacts against: the user and the
//// model alike, through one parser, so every spelling means the same tokens
//// whoever asks.

import albedo_ext_commands/extension
import albedo_sdk/command.{Data, Invocation, ModelCall, UserCall}
import gleam/dict
import gleam/json
import gleam/list
import gleam/string

/// Unread by `/compact-at`: the store handle, selection, and invalidation an
/// invocation carries.
@external(erlang, "gleam@function", "identity")
fn unused(value: a) -> b

/// The state operation `/compact-at` asked for, or the error it answered.
fn ask(window: List(String), caller: command.Caller) -> Result(String, String) {
  let invocation =
    Invocation(
      state: fn(op) { Ok(command.JsonState(json.string(string.inspect(op)))) },
      session: "self",
      storage: unused(Nil),
      selection: unused(Nil),
      invalidate: unused(Nil),
      intake_port: fn() { Error(Nil) },
    )
  let args = list.map(window, fn(raw) { #("window", raw) }) |> dict.from_list
  case extension.compact_at().run(invocation, caller, args) {
    Ok(Data(value)) -> Ok(json.to_string(value))
    Ok(_) -> Error("not data")
    Error(error) -> Error(error)
  }
}

pub fn the_model_and_the_user_set_the_same_window_test() -> Nil {
  let table = [
    #([], "CompactAtGet"),
    #(["100k"], "CompactAtSet(Some(100000))"),
    #([" 250000 "], "CompactAtSet(Some(250000))"),
    #(["default"], "CompactAtSet(None)"),
    #([" Reset"], "CompactAtSet(None)"),
  ]
  list.each(table, fn(row) {
    let #(window, op) = row
    let expected = Ok(json.to_string(json.string(op)))
    assert ask(window, ModelCall) == expected as string.inspect(row)
    assert ask(window, UserCall) == expected as string.inspect(row)
  })
}

pub fn an_unreadable_window_is_refused_for_both_callers_test() -> Nil {
  list.each(["nope", "-5", "0"], fn(raw) {
    let assert Error(user) = ask([raw], UserCall) as raw
    assert ask([raw], ModelCall) == Error(user)
  })
}

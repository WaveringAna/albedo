//// Switching the model is the user's: the model may read the selection
//// through `/model`, and asking it to change one is refused before the
//// session hears of it. Its own effort and tier it may choose, and the
//// session is told who chose. A defect lets the model switch its own model
//// mid-turn, or reports the model's choice as the user's. The commands run
//// as the kernel's `commands` binding calls them, with the session state
//// recorded.

import albedo_ext_commands
import albedo_sdk/command.{Data, Invocation, ModelCall, UserCall}
import albedo_sdk/extension
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string

/// Unread by these commands: the store handle and selection an invocation
/// carries.
@external(erlang, "gleam_stdlib", "identity")
fn unused(value: a) -> b

fn find(name: String) -> command.Command(command.Invocation) {
  let assert Ok(found) =
    albedo_ext_commands.extension().plugins
    |> list.flat_map(fn(plugin) {
      case plugin {
        extension.CommandPlugin(commands) -> commands
        _ -> []
      }
    })
    |> list.find(fn(declared) { declared.name == name })
  found
}

/// The state operation the command asked for, or the error it answered.
fn ask(
  name: String,
  args: List(#(String, String)),
  caller: command.Caller,
) -> Result(String, String) {
  let invocation =
    Invocation(
      state: fn(op) { Ok(command.JsonState(json.string(string.inspect(op)))) },
      session: "self",
      storage: unused(Nil),
      selection: unused(Nil),
      invalidate: fn(_, _, _) { Nil },
      intake_port: fn() { Error(Nil) },
    )
  case find(name).run(invocation, caller, dict.from_list(args)) {
    Ok(Data(value)) -> Ok(json.to_string(value))
    Ok(_) -> Error("not data")
    Error(error) -> Error(error)
  }
}

pub fn only_the_user_changes_the_model_test() -> Nil {
  let reads = [#("/model", []), #("/effort", [])]
  list.each(reads, fn(read) {
    let assert Ok(op) = ask(read.0, read.1, ModelCall)
    assert ask(read.0, read.1, UserCall) == Ok(op)
  })
  let changes = [
    #("/model", [#("model", "o3-mini")]),
    #("/model", [#("model", "o3-mini"), #("effort", "low")]),
  ]
  list.each(changes, fn(change) {
    let assert Error(_) = ask(change.0, change.1, ModelCall)
    let assert Ok(op) = ask(change.0, change.1, UserCall)
    assert string.contains(op, "Select") as op
  })
}

pub fn a_choice_of_effort_or_tier_names_its_caller_test() -> Nil {
  list.each([ModelCall, UserCall], fn(caller) {
    assert ask("/effort", [#("level", "high")], caller)
      == Ok(recorded(command.EffortSelect("high", caller)))
    assert ask("/tier", [#("tier", "fast")], caller)
      == Ok(recorded(command.TierSelect(Some("fast"), caller)))
  })
}

fn recorded(op: command.StateOp) -> String {
  json.to_string(json.string(string.inspect(op)))
}

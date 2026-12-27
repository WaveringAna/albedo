//// Who may ask `/kernel` for what. The model may read its kernel's status and
//// restart another session's kernel, never restart or upgrade its own: a
//// model that restarts its own kernel ends the turn it is running in. A
//// restart of another session keeps the caller, so the session layer can
//// refuse a model that names a session it does not own. Every combination
//// of action, target and caller is checked against a hand-worked table.

import albedo/kernel/execution/kernel_command
import albedo_sdk/command
import gleam/dict
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/string

/// Unread by `/kernel`: the store handle and selection an invocation carries.
@external(erlang, "gleam@function", "identity")
fn unused(value: a) -> b

/// The state operation `/kernel` asked for, or the error it answered.
fn ask(
  action: String,
  session: String,
  caller: command.Caller,
) -> Result(command.StateOp, Nil) {
  let asked = process.new_subject()
  let invocation =
    command.Invocation(
      state: fn(op) {
        process.send(asked, op)
        Ok(command.JsonState(json.null()))
      },
      session: "self",
      storage: unused(Nil),
      selection: unused(Nil),
      invalidate: fn(_, _, _) { Nil },
      intake_port: fn() { Error(Nil) },
    )
  let args =
    [#("action", action), #("session", session)]
    |> list.filter(fn(arg) { arg.1 != "" })
    |> dict.from_list
  case kernel_command.kernel().run(invocation, caller, args) {
    Ok(_) -> {
      let assert Ok(op) = process.receive(asked, 0)
      Ok(op)
    }
    Error(_) -> {
      assert process.receive(asked, 0) == Error(Nil)
      Error(Nil)
    }
  }
}

pub fn the_model_never_restarts_or_upgrades_its_own_kernel_test() -> Nil {
  let user = command.UserCall
  let model = command.ModelCall
  let table = [
    #("", "", user, Ok(command.KernelReport)),
    #("", "", model, Ok(command.KernelReport)),
    #("restart", "", user, Ok(command.KernelRestart)),
    #("restart", "", model, Error(Nil)),
    #("upgrade", "", user, Ok(command.KernelUpgrade)),
    #("upgrade", "", model, Error(Nil)),
    #("restart", "kid", user, Ok(command.KernelRestartOf("kid", user))),
    #("restart", "kid", model, Ok(command.KernelRestartOf("kid", model))),
    #("upgrade", "kid", user, Error(Nil)),
    #("upgrade", "kid", model, Error(Nil)),
    #("", "kid", user, Error(Nil)),
    #("", "kid", model, Error(Nil)),
    #("reboot", "", user, Error(Nil)),
    #("reboot", "", model, Error(Nil)),
  ]
  list.each(table, fn(row) {
    let #(action, session, caller, expected) = row
    assert ask(action, session, caller) == expected as string.inspect(row)
  })
}

//// Native session facts needed by a component runtime's composition capture.

import albedo/records/storage/sessions/family as core_family
import albedo_sdk/session_info

import albedo/records/history/conversation
import albedo/runtime
import albedo_model as types
import gleam/option.{None}

pub fn initialise(host: runtime.Runtime) -> Nil {
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  Nil
}

pub fn create(host: runtime.Runtime, id: String, workspace: String) -> Nil {
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "component session",
        workspace,
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

//// Session-scoped shell command execution, output streaming, and receipt
//// delivery for the session coordinator.

import albedo/observation/events as view
import albedo/platform/refusal.{type Refusal}
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/records/storage/submission as submitted
import albedo/records/turn
import albedo/runtime
import albedo/session/session_state.{type State}
import albedo/session/turns/session_shared
import albedo_process/actor_call
import albedo_sdk/input
import albedo_sdk/location
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

@internal
pub type Messages(message) {
  Messages(
    changed: fn(shell_commands.Command, Subject(Nil)) -> message,
    ended: fn(
      String,
      shell_commands.Status,
      Option(Int),
      Option(String),
      Subject(Result(Nil, String)),
    ) -> message,
  )
}

@internal
pub fn post_finished_shell_receipts(
  host: runtime.Runtime,
  id: String,
  shells: List(shell_commands.Command),
) -> Nil {
  list.each(shells, fn(command) {
    case command.status {
      shell_commands.Running -> Ok(False)
      _ ->
        mail.post_input(
          runtime.ledger(host),
          shell_commands.receipt(id, command),
        )
    }
  })
}

@internal
pub fn stop_shell_worker(state: State(message)) -> Nil {
  case state.shell_worker {
    Some(#(_, worker)) -> shell_commands.stop(worker)
    None -> Nil
  }
}

@internal
pub fn start_shell(
  state: State(message),
  id: String,
  command: String,
  reply: Subject(Result(shell_commands.Command, Refusal)),
  messages: Messages(message),
) -> actor.Next(State(message), message) {
  let #(closing, resetting, cwd, session_id) = #(
    state.closing,
    state.workspace_reset != None,
    state.info.cwd,
    state.info.id,
  )
  let admitted =
    shell_commands.admit(
      runtime.ledger(state.host),
      state.info.id,
      id,
      command,
      fn(db) {
        use _ <- result.try(family.open_in(db, session_id))
        case closing || resetting || cwd == "" {
          True -> Error(refusal.Unavailable("shell_command_unavailable"))
          False ->
            case location.parse(cwd) {
              Ok(location.Local(_)) -> Ok(Nil)
              _ -> Error(refusal.ShellCommandRemoteUnsupported)
            }
        }
      },
    )
  case admitted {
    Error(error) -> session_shared.answer(state, reply, Error(error))
    Ok(#(command, False)) -> session_shared.answer(state, reply, Ok(command))
    Ok(#(command, True)) ->
      launch_shell_worker(state, id, command, reply, messages)
  }
}

fn launch_shell_worker(
  state: State(message),
  id: String,
  command: shell_commands.Command,
  reply: Subject(Result(shell_commands.Command, Refusal)),
  messages: Messages(message),
) -> actor.Next(State(message), message) {
  let #(ledger, session, self) = #(
    runtime.ledger(state.host),
    state.info.id,
    state.self,
  )
  let notify = fn(command) {
    actor_call.try_call(self, 5000, messages.changed(command, _))
    |> result.replace_error("session did not acknowledge shell output")
  }
  let ended = fn(status, code, error) {
    actor_call.try_call(self, 5000, messages.ended(id, status, code, error, _))
  }
  let failed = fn(error) {
    // Whatever was captured is flushed before the outcome is recorded.
    let _synced = shell_commands.sync(ledger, session, id)
    case ended(shell_commands.Failed, None, Some(error)) {
      // No actor is left to own the outcome. A replacement actor also
      // reconciles running records before admitting any new command.
      Error(actor_call.CalleeDown) -> {
        let _finished =
          shell_commands.finish(
            ledger,
            session,
            id,
            shell_commands.Interrupted,
            None,
            Some(error),
          )
        Nil
      }
      _ -> Nil
    }
  }
  let receive = fn(text) {
    use frame <- result.try(shell_commands.decode_frame(text))
    case frame {
      shell_commands.Output(text, truncated) -> {
        use command <- result.try(shell_commands.append(
          ledger,
          session,
          id,
          text,
          truncated,
        ))
        notify(command)
      }
      shell_commands.Ended(status, code, error) -> {
        use _ <- result.try(shell_commands.sync(ledger, session, id))
        ended(status, code, error)
        |> result.replace_error("session did not acknowledge shell completion")
        |> result.flatten
      }
    }
  }
  let worker =
    shell_commands.start(state.info.cwd, command.command, receive, failed)
  session_shared.answer(
    session_state.State(
      ..state,
      shell_commands: [command, ..state.shell_commands],
      shell_worker: Some(#(id, worker)),
    )
      |> session_state.emit(view.ShellCommand(command)),
    reply,
    Ok(command),
  )
}

@internal
pub fn handle_stop_shell(
  state: State(message),
  id: String,
  reply: Subject(Result(shell_commands.Command, Refusal)),
) -> actor.Next(State(message), message) {
  case state.shell_worker {
    Some(#(running, worker)) if running == id -> shell_commands.stop(worker)
    _ -> Nil
  }
  session_shared.answer(
    state,
    reply,
    shell_commands.read(runtime.ledger(state.host), state.info.id, id),
  )
}

@internal
pub fn handle_shell_changed(
  state: State(message),
  command: shell_commands.Command,
  reply: Subject(Nil),
) -> actor.Next(State(message), message) {
  let worker = case state.shell_worker {
    Some(#(id, _))
      if id == command.id && command.status != shell_commands.Running
    -> None
    other -> other
  }
  let state =
    session_state.State(..state, shell_worker: worker, shell_commands: [
      command,
      ..list.filter(state.shell_commands, fn(c) { c.id != command.id })
    ])
    |> session_state.emit(view.ShellCommand(command))
    |> queue_shell(command)
    |> session_shared.flush_attached
  session_shared.answer(state, reply, Nil)
}

@internal
pub fn handle_shell_ended(
  state: State(message),
  id: String,
  status: shell_commands.Status,
  code: Option(Int),
  error: Option(String),
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State(message), message) {
  case
    shell_commands.finish(
      runtime.ledger(state.host),
      state.info.id,
      id,
      status,
      code,
      error,
    )
  {
    Error(error) ->
      session_shared.answer(
        session_state.emit(state, view.error(error)),
        reply,
        Error(error),
      )
    Ok(command) -> {
      let state =
        session_state.State(
          ..state,
          shell_worker: case state.shell_worker {
            Some(#(running, _)) if running == id -> None
            other -> other
          },
          shell_commands: [
            command,
            ..list.filter(state.shell_commands, fn(c) { c.id != command.id })
          ],
        )
        |> session_state.emit(view.ShellCommand(command))
        |> queue_shell(command)
        |> session_shared.flush_attached
      session_shared.answer(state, reply, Ok(Nil))
    }
  }
}

@internal
pub fn handle_report_shell_delivery(
  state: State(message),
  id: String,
  texts: List(String),
  reply: Subject(Nil),
) -> actor.Next(State(message), message) {
  let state = case turn.live(state.activity, id) {
    False -> state
    True ->
      case
        conversation.acknowledge_shells(
          runtime.ledger(state.host),
          state.info.id,
          texts,
        )
      {
        Error(error) ->
          session_state.emit(
            state,
            view.error("shell delivery acknowledgment failed: " <> error),
          )
        Ok(commands) ->
          list.fold(commands, state, fn(state, command) {
            session_state.emit(state, view.ShellCommand(command))
          })
      }
  }
  session_shared.answer(state, reply, Nil)
}

/// A finished command's receipt waits in the inbox like any input: a running
/// turn reads it at its next step, and a resting session writes it into its
/// transcript at once (`flush_attached`).
fn queue_shell(
  state: State(message),
  command: shell_commands.Command,
) -> State(message) {
  case command.status {
    shell_commands.Running -> state
    _ ->
      case
        mail.post_input(
          runtime.ledger(state.host),
          shell_commands.receipt(state.info.id, command),
        )
      {
        Error(refused) ->
          session_state.emit(
            state,
            view.error(
              "shell receipt not queued: " <> input.refused_text(refused),
            ),
          )
        Ok(_) -> state
      }
  }
}

/// `remember_committed` already published the transcript rows in order.
/// Update the pending commands for both opening and steering commits.
@internal
pub fn publish_turn_shells(
  state: State(message),
  submissions: List(submitted.Submission),
) -> State(message) {
  list.fold(submissions, state, fn(state, submission) {
    case submission.source {
      submitted.Shell(id) -> {
        let receipt =
          shell_commands.read(runtime.ledger(state.host), state.info.id, id)
          |> result.map_error(refusal.explain)
        session_state.shell_attached(state, id, receipt)
      }
      _ -> state
    }
  })
}

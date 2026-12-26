//// Runs the session start a suggestion holds. The daemon does this when the
//// person chooses the suggestion, so no model turn stands between the choice
//// and the session.

import albedo_questions/types.{type Start}
import albedo_sdk/extension
import albedo_sdk/session_control
import albedo_sdk/sessions
import albedo_sdk/worktree
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Ends the brief of a chosen session, which works for the person who chose
/// it. An answer to the suggesting session would only wake it.
const chosen =
  "\n\nThe user chose to start this session from a suggestion and reads it directly. Report here. The session that suggested it does not wait for an answer."

/// Starts the root peer `start` describes, owned by the session that
/// suggested it, as `agents.start` does. It owes that session no answer.
/// Returns the new session's ID.
pub fn run(
  daemon: extension.Daemon,
  caller: String,
  name: String,
  start: Start,
) -> Result(String, String) {
  case start.worktree {
    False -> start_at(daemon, caller, name, start, start.cwd)
    True -> {
      use service <- result.try(daemon.worktrees(caller))
      use base <- result.try(base_folder(daemon, caller, start.cwd))
      use made <- result.try(service.create_for_agent(
        daemon.storage,
        base,
        name,
        caller,
      ))
      case start_at(daemon, caller, name, start, made.workspace) {
        Ok(session) -> {
          // The session already runs there, so a failed record costs only the
          // link shown between them.
          let _attached =
            service.attach_session(daemon.storage, made.id, session)
          Ok(session)
        }
        Error(error) -> {
          remove_unused(daemon, service, base, made)
          Error(error)
        }
      }
    }
  }
}

fn start_at(
  daemon: extension.Daemon,
  caller: String,
  name: String,
  start: Start,
  cwd: String,
) -> Result(String, String) {
  session_control.start(
    daemon.control,
    session_control.Peer(
      caller:,
      task: start.task <> chosen <> note(start),
      name:,
      model: start.model,
      cwd:,
      role: start.role,
      effort: start.effort,
      tier: start.tier,
      prompts: None,
      assistant_name: None,
      answered: False,
    ),
  )
  |> result.map(fn(info) { info.id })
}

fn note(start: Start) -> String {
  case start.note {
    "" -> ""
    written ->
      "\n\nThe user added this note when they started it. It wins where it differs from the task above:\n"
      <> written
  }
}

fn base_folder(
  daemon: extension.Daemon,
  caller: String,
  cwd: String,
) -> Result(String, String) {
  case cwd {
    "" ->
      sessions.describe(daemon.storage, [caller])
      |> result.try(fn(found) {
        list.first(found) |> result.replace_error("session not found")
      })
      |> result.map(fn(found) { found.workspace })
    _ -> Ok(cwd)
  }
}

/// Removes the worktree made for a session that did not start. A start whose
/// reply was lost may still have made the session, so an occupied worktree
/// stays.
fn remove_unused(
  daemon: extension.Daemon,
  service: worktree.Worktrees,
  base: String,
  made: worktree.Worktree,
) -> Nil {
  case sessions.occupied(daemon.storage, made.workspace) {
    Ok(False) -> {
      let _removed = service.remove(daemon.storage, base, made.id, True)
      Nil
    }
    _ -> Nil
  }
}

/// The offered model a suggestion names, given with or without its provider.
pub fn offered(models: List(String), model: String) -> Option(String) {
  use <- bool.guard(list.contains(models, model), Some(model))
  list.find(models, fn(each) { bare(each) == model }) |> option.from_result
}

fn bare(model: String) -> String {
  case string.split_once(model, "/") {
    Ok(#(_, name)) -> name
    Error(_) -> model
  }
}

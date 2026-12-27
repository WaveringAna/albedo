//// The kernel's `cells` and `session` host routes: saved cells, their notices,
//// and the session facts the kernel and its plugins ask for. `kernel/base`
//// binds them.

import albedo/kernel as python
import albedo/kernel/execution/state_file
import albedo/kernel/journal
import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/cell_title
import albedo_sdk/command
import albedo_sdk/input
import albedo_sdk/notice
import albedo_sdk/rpc
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

/// Session metadata is requested by the kernel and its plugins, not injected
/// into the kernel environment. `session.state` is the path of the session's
/// saved namespace, null for a session that has none.
pub fn session(
  cwd: String,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "session.cwd" -> {
      use _ <- result.try(
        rpc.fields(args, [], #("invalid", "session.cwd takes no arguments")),
      )
      Ok(json.string(cwd))
    }
    "session.state" -> {
      use _ <- result.try(
        rpc.fields(args, [], #("invalid", "session.state takes no arguments")),
      )
      Ok(json.nullable(state_file.path(settings.home(), session), json.string))
    }
    _ -> Error(#("session", "unknown session operation"))
  }
}

pub fn handle(
  scope: storage.Storage,
  inbox: input.Inbox,
  session: String,
  session_state: command.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "cells.completed" -> {
      use posted <- result.try(parse(
        args,
        ["key", "display", "text"],
        notice.posted_decoder(session, "cell"),
      ))
      notice.post(inbox, scope, posted)
    }
    "cells.withdraw" -> {
      use keys <- result.try(parse(args, ["keys", "ids"], notice.keys_decoder()))
      notice.withdraw(inbox, scope, session, keys)
      |> result.replace(json.null())
    }
    "cells.waiting" -> {
      use keys <- result.try(parse(args, ["keys", "ids"], notice.keys_decoder()))
      notice.waiting(inbox, scope, session, keys)
    }
    "cells.list" -> list_cells(scope, session, args)
    // A turn that needs no user-facing output may end cleanly via
    // `cells.end_turn`; `cells.no_reply` stays accepted for older kernels.
    // `turn` is the turn that ran the calling cell. A kernel from before it
    // names none, which quiets whichever turn is running.
    "cells.end_turn" | "cells.no_reply" -> {
      use turn <- result.try(parse(
        args,
        ["turn"],
        decode.optional_field(
          "turn",
          None,
          decode.map(decode.string, Some),
          decode.success,
        ),
      ))
      command.state_json(
        session_state.state,
        command.QuietTurn(turn:, waits: False),
      )
      |> result.map_error(command.state_error_text)
    }
    "cells.read"
    | "cells.trace"
    | "cells.draft"
    | "cells.prepare"
    | "cells.started"
    | "cells.finish" -> cells(scope, session, method, args)
    _ -> Error("unknown cells operation")
  }
  |> result.map_error(fn(message) {
    case message {
      _ if message == journal.already_finished -> #("finished", message)
      _ -> #("cell", message)
    }
  })
}

fn list_cells(
  scope: storage.Storage,
  session: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use limit <- result.try(parse(
    args,
    ["limit"],
    decode.optional_field("limit", 20, decode.int, decode.success),
  ))
  case limit < 1 || limit > 200 {
    True -> Error("1 <= limit <= 200 required")
    False ->
      journal.recent(scope, session, limit)
      |> result.map(json.array(_, summary_json))
  }
}

/// A cell without its source: what `cells.info` and `cells.list` show.
fn summary_json(cell: journal.Cell) -> json.Json {
  json.object([
    #("id", json.string(cell.id)),
    #("status", json.string(status(cell))),
    #("started", json.bool(cell.started)),
    #("parent", json.nullable(cell.parent, json.string)),
    #("finished", json.bool(cell.outcome != None)),
    #("duration", json.nullable(duration(cell), json.float)),
    #("first_line", json.string(cell_title.first_line(cell.source))),
  ])
}

/// Wall seconds a finished cell ran, when its outcome recorded them.
fn duration(cell: journal.Cell) -> Option(Float) {
  case cell.outcome {
    Some(Ok(outcome)) -> outcome.duration
    _ -> None
  }
}

/// ok, error, or interrupted once finished; lost or unavailable when the
/// kernel could not run it; started when it began without a recorded end
/// (effects unknown); saved when it never started.
fn status(cell: journal.Cell) -> String {
  case cell.outcome, cell.started {
    Some(Ok(outcome)), _ -> cell_status.wire_name(outcome.status)
    Some(Error(python.Lost)), _ -> "lost"
    Some(Error(_)), _ -> "unavailable"
    None, True -> "started"
    None, False -> "saved"
  }
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  rpc.args(args, allowed, decoder, "invalid cell arguments")
}

fn replacements_decoder() -> decode.Decoder(List(#(String, String))) {
  let pair = {
    use old <- decode.field(0, decode.string)
    use new <- decode.field(1, decode.string)
    decode.success(#(old, new))
  }
  decode.field("replacements", decode.list(pair), decode.success)
}

fn cells(
  scope: storage.Storage,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use id <- result.try(
    decode.run(args, decode.field("id", decode.string, decode.success))
    |> result.replace_error("invalid cell arguments"),
  )
  use cell <- result.try(journal.get(scope, id))
  use _ <- result.try(case cell.session == session {
    True -> Ok(Nil)
    False -> Error("cell belongs to another session")
  })
  case method {
    "cells.read" -> {
      use _ <- result.try(parse(args, ["id"], decode.success(Nil)))
      Ok(to_json(cell))
    }
    "cells.trace" -> {
      use _ <- result.try(parse(args, ["id"], decode.success(Nil)))
      journal.trace(scope, id)
      |> option.to_result(
        "no trace for that cell; a trace is recorded when the cell finishes",
      )
    }
    "cells.started" -> {
      use call <- result.try(parse(
        args,
        ["id", "call"],
        decode.optional_field(
          "call",
          None,
          decode.optional(decode.string),
          decode.success,
        ),
      ))
      journal.mark_started(scope, id, call) |> result.replace(json.null())
    }
    "cells.finish" -> {
      use outcome <- result.try(parse(
        args,
        ["id", "outcome"],
        decode.field("outcome", python.outcome_decoder(), decode.success),
      ))
      case outcome.id == id {
        True ->
          journal.settle(scope, id, Ok(outcome), [], None)
          |> result.replace(json.null())
        False -> Error("cell result id differs")
      }
    }
    "cells.draft" -> {
      use replacements <- result.try(parse(
        args,
        ["id", "replacements"],
        replacements_decoder(),
      ))
      journal.draft(scope, id, replacements) |> result.map(json.string)
    }
    "cells.prepare" -> {
      let decoder = {
        use replacements <- decode.then(replacements_decoder())
        use allow <- decode.field("allow_partial", decode.bool)
        decode.success(#(replacements, allow))
      }
      use #(replacements, allow) <- result.try(parse(
        args,
        ["id", "replacements", "allow_partial"],
        decoder,
      ))
      journal.prepare(scope, id, replacements, allow) |> result.map(to_json)
    }
    _ -> Error("unknown cell operation")
  }
}

fn to_json(cell: journal.Cell) -> json.Json {
  json.object([
    #("id", json.string(cell.id)),
    #("source", json.string(cell.source)),
    #("started", json.bool(cell.started)),
    #("parent", json.nullable(cell.parent, json.string)),
    #("finished", json.bool(cell.outcome != None)),
    #("status", json.string(status(cell))),
    #("duration", json.nullable(duration(cell), json.float)),
  ])
}

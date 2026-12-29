//// The agents routes a daemon serves to the one its sessions moved from:
//// that daemon authorized a handle call there and asks it here, through its
//// relay. `act` is the call itself, shared with the tool.

import albedo_bytes/term
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/http_api as api
import albedo_sdk/rpc
import albedo_sdk/search
import albedo_sdk/session_control as agents
import albedo_sdk/storage
import albedo_sdk/tool
import albedo_wire/transfers as wire
import albedo_wire_router as router
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The local directory and handle calls authorized by the session's source.
pub fn routes(
  local_page: fn(storage.Storage, agents.Control, dynamic.Dynamic) ->
    Result(json.Json, String),
) -> api.Routes(extension.Daemon) {
  api.Routes("agents", fn(daemon: extension.Daemon, _req, route, matched) {
    case route {
      router.FindLocalAgents -> {
        use args <- result.try(api.matched_schema(
          matched,
          wire.find_local_agents_request_decoder(),
        ))
        local_page(daemon.storage, daemon.control, term.to_dynamic(args))
        |> result.map(api.reply(200, _))
        |> result.map_error(api.Failure(422, "agents_refused", _))
      }
      router.RunMovedAgentCall(target, op) -> {
        // The RPC owns each operation's arguments and returns its JSON result
        // unchanged to both local and moved callers.
        use args <- result.try(api.matched_schema(
          matched,
          wire.run_moved_agent_call_request_decoder(),
        ))
        act(
          daemon.storage,
          daemon.control,
          "",
          target,
          op,
          term.to_dynamic(args),
        )
        |> result.map(api.reply(200, _))
        |> result.map_error(api.Failure(422, "agents_refused", _))
      }
      _ -> Error(api.not_found())
    }
  })
}

/// One handle call on `target` for `caller`, once authorized: here by
/// `dispatch`, or by the daemon a moved session left, which authorized it
/// there (`dispatch`).
pub fn act(
  db: storage.Storage,
  control: agents.Control,
  caller: String,
  target: String,
  op: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  case wire.run_moved_agent_call_parameter_op_from_string(op) {
    Ok(wire.RunMovedAgentCallParameterOpSwitch) -> {
      use model <- result.try(text(args, "model"))
      use tier <- result.try(optional_text(args, "tier"))
      use #(model, pending) <- result.map(agents.switch(
        control,
        caller,
        target,
        model,
        tier,
      ))
      json.object([
        #("model", json.string(model)),
        #("pending", json.bool(pending)),
      ])
    }
    Ok(wire.RunMovedAgentCallParameterOpClose) ->
      agents.close(control, target)
      |> result.replace(json.bool(True))
    Ok(wire.RunMovedAgentCallParameterOpCancel) -> {
      use tree <- result.try(tree_flag(args))
      stop_all(db, control, [target], tree)
    }
    Ok(wire.RunMovedAgentCallParameterOpMessages) -> {
      use #(seq, through, offset, limit) <- result.try(rpc.args(
        args,
        ["id", "seq", "through", "offset", "limit"],
        {
          use seq <- decode.field("seq", decode.int)
          use through <- decode.field("through", decode.optional(decode.int))
          use offset <- decode.field("offset", decode.int)
          use limit <- decode.field("limit", decode.int)
          decode.success(#(seq, through, offset, limit))
        },
        "seq, offset and limit must be integers; through an integer or null",
      ))
      tool.transcript_read(db, target, seq, through, offset, limit)
    }
    Ok(wire.RunMovedAgentCallParameterOpSearchMessages) -> {
      use #(pattern, limit, offset, after, before) <- result.try(rpc.args(
        args,
        ["id", "pattern", "limit", "offset", "after_seq", "before_seq"],
        {
          use pattern <- decode.field("pattern", decode.string)
          use limit <- decode.field("limit", decode.int)
          use offset <- decode.field("offset", decode.int)
          use after <- decode.field("after_seq", decode.optional(decode.int))
          use before <- decode.field("before_seq", decode.optional(decode.int))
          decode.success(#(pattern, limit, offset, after, before))
        },
        "pattern must be a string; limit and offset integers; after_seq and before_seq integers or null",
      ))
      search.transcript_grep(
        db,
        target,
        pattern,
        limit,
        offset,
        after,
        before,
        target == caller,
      )
    }
    Error(Nil) -> Error("unknown agents call " <> op)
  }
}

pub fn tree_flag(args: dynamic.Dynamic) -> Result(Bool, String) {
  decode_projected(
    args,
    decode.field("tree", decode.bool, decode.success),
    "tree must be a boolean",
  )
}

/// Interrupts each session's running turn, and with `tree` the turns of
/// everything beneath it, parents first so none can answer a stop by
/// spawning. Answers the sessions that were running.
pub fn stop_all(
  db: storage.Storage,
  control: agents.Control,
  sessions: List(String),
  tree: Bool,
) -> Result(json.Json, String) {
  use stopped <- result.try(stop_each(db, control, sessions, tree))
  Ok(json.array(stopped, json.string))
}

fn stop_each(
  db: storage.Storage,
  control: agents.Control,
  sessions: List(String),
  tree: Bool,
) -> Result(List(String), String) {
  list.try_fold(sessions, [], fn(stopped, session) {
    use running <- result.try(agents.stop(control, session))
    let stopped = case running {
      True -> list.append(stopped, [session])
      False -> stopped
    }
    case tree {
      False -> Ok(stopped)
      True -> {
        use below <- result.try(family.children(db, session))
        use more <- result.try(stop_each(
          db,
          control,
          list.map(below, fn(member) { member.session }),
          tree,
        ))
        Ok(list.append(stopped, more))
      }
    }
  })
}

pub fn text(args: dynamic.Dynamic, name: String) -> Result(String, String) {
  decode_projected(
    args,
    decode.field(name, decode.string, decode.success),
    name <> " must be a string",
  )
}

/// An argument that may be left out or null, but not blank.
pub fn optional_text(
  args: dynamic.Dynamic,
  name: String,
) -> Result(Option(String), String) {
  use value <- result.try(decode_projected(
    args,
    decode.optional_field(
      name,
      None,
      decode.optional(decode.string),
      decode.success,
    ),
    name <> " must be a string",
  ))
  case option.map(value, string.trim) {
    Some("") -> Error(name <> " must be a non-empty string")
    value -> Ok(value)
  }
}

fn decode_projected(
  args: dynamic.Dynamic,
  decoder: decode.Decoder(a),
  invalid: String,
) -> Result(a, String) {
  decode.run(args, decoder) |> result.replace_error(invalid)
}

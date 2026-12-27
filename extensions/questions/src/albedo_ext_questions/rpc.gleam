//// Kernel host RPC handler for `questions.*`.

import albedo_ext_questions/starting
import albedo_questions/asking
import albedo_questions/ledger
import albedo_questions/types
import albedo_sdk/command
import albedo_sdk/family
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/session_control
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn handle(
  context: host.Context,
  method: String,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  dispatch(context, method, arguments) |> result.map_error(describe)
}

fn dispatch(
  context: host.Context,
  method: String,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  case method {
    "questions.ask" -> ask(context, arguments)
    "questions.suggest" -> suggest(context, arguments)
    "questions.list" -> list_sets(context, arguments)
    "questions.get" -> get_set(context, arguments)
    "questions.answer" -> answer_set(context, arguments)
    "questions.dismiss" -> dismiss_set(context, arguments)
    "questions.withdraw" -> withdraw_set(context, arguments)
    "questions.wait" -> wait_set(context, arguments)
    _ -> Error(ledger.Invalid("unknown questions operation: " <> method))
  }
}

fn ask(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let invalid = ledger.Invalid("invalid questions.ask arguments")
  let decoder = {
    use raw_questions <- decode.field("questions", decode.dynamic)
    use blocking <- decode.optional_field("blocking", True, decode.bool)
    use title <- decode.optional_field(
      "title",
      "",
      decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
    )
    use to <- decode.optional_field("to", None, decode.optional(decode.string))
    decode.success(#(raw_questions, blocking, title, to))
  }
  use #(raw_questions, blocking, title, raw_to) <- result.try(rpc.args(
    arguments,
    ["questions", "blocking", "title", "to"],
    decoder,
    invalid,
  ))
  let to = case raw_to {
    Some(value) ->
      case string.trim(value) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    None -> None
  }
  use created <- result.map(case to {
    None -> {
      use member <- result.try(
        family.get(context.storage, context.session)
        |> result.map_error(ledger.Storage),
      )
      asking.create(
        context.storage,
        context.inbox,
        context.session,
        option.is_some(member),
        raw_questions,
        title,
        blocking,
      )
    }
    Some(address) -> ask_agent(context, raw_questions, title, blocking, address)
  })
  asking.announce(context.session_state, created)
  types.set_to_json(created)
}

/// Offers the person sessions to start. Each model is checked now, while the
/// agent can still correct it, since no turn follows the person's choice.
fn suggest(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let decoder = {
    use raw <- decode.field("suggestions", decode.dynamic)
    use title <- decode.optional_field("title", "", decode.string)
    decode.success(#(raw, title))
  }
  use #(raw, title) <- result.try(rpc.args(
    arguments,
    ["suggestions", "title"],
    decoder,
    ledger.Invalid("invalid questions.suggest arguments"),
  ))
  use question <- result.try(
    types.parse_suggestions(raw) |> result.map_error(ledger.Invalid),
  )
  use member <- result.try(
    family.get(context.storage, context.session)
    |> result.map_error(ledger.Storage),
  )
  use <- bool.guard(
    option.is_some(member),
    Error(ledger.Forbidden(
      "subagents cannot suggest sessions to the user; mail your parent the suggestions",
    )),
  )
  use models <- result.try(
    session_control.models(context.control, context.session, None)
    |> result.map_error(ledger.Storage),
  )
  use options <- result.try(
    list.try_map(question.options, fn(item) {
      case item.start {
        None -> Ok(item)
        Some(start) ->
          case starting.offered(models, start.model) {
            Some(model) ->
              Ok(
                types.OptionItem(
                  ..item,
                  start: Some(types.Start(..start, model:)),
                ),
              )
            None ->
              Error(ledger.Invalid(
                "unknown model for \""
                <> item.label
                <> "\": "
                <> start.model
                <> "; choose one from await agents.models()",
              ))
          }
      }
    }),
  )
  use created <- result.map(
    ledger.create(
      context.storage,
      context.inbox,
      context.session,
      "",
      None,
      "",
      title,
      False,
      [types.Question(..question, options:)],
    ),
  )
  asking.announce(context.session_state, created)
  types.set_to_json(created)
}

fn ask_agent(
  context: host.Context,
  raw_questions: Dynamic,
  title: String,
  blocking: Bool,
  address: String,
) -> Result(types.QuestionSet, ledger.Error) {
  use questions <- result.try(
    types.parse_questions(raw_questions) |> result.map_error(ledger.Invalid),
  )
  use caller_member <- result.try(
    family.get(context.storage, context.session)
    |> result.map_error(ledger.Storage),
  )
  let asker_name = case caller_member {
    Some(member) -> member.name
    None -> ""
  }
  use resolved <- result.try(
    family.resolve(context.storage, context.session, address)
    |> result.map_error(ledger.Invalid),
  )
  use <- bool.guard(
    resolved.session == context.session,
    Error(ledger.Invalid("cannot ask questions to your own session")),
  )
  use closed <- result.try(
    family.closed(context.storage, resolved.session)
    |> result.map_error(ledger.Storage),
  )
  use <- bool.guard(
    closed,
    Error(ledger.Invalid(
      "target agent '"
      <> resolved.name
      <> "' is closed and cannot answer questions",
    )),
  )
  ledger.create(
    context.storage,
    context.inbox,
    context.session,
    asker_name,
    Some(resolved.session),
    resolved.name,
    title,
    blocking,
    questions,
  )
}

fn list_sets(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let invalid = ledger.Invalid("invalid questions.list arguments")
  let decoder = {
    use status <- decode.optional_field(
      "status",
      None,
      decode.optional(decode.string),
    )
    use incoming <- decode.optional_field("incoming", False, decode.bool)
    decode.success(#(status, incoming))
  }
  use #(status_filter, incoming) <- result.try(rpc.args(
    arguments,
    ["status", "incoming"],
    decoder,
    invalid,
  ))
  use parsed_status <- result.try(case status_filter {
    None -> Ok(None)
    Some("") -> Ok(None)
    Some(value) ->
      types.parse_status(value)
      |> result.map(Some)
      |> result.map_error(ledger.Invalid)
  })
  use sets <- result.map(ledger.list_session_sets(
    context.storage,
    context.session,
  ))
  let filtered =
    sets
    |> list.filter(fn(set) {
      let matches_dir = case incoming {
        True -> set.target_session == Some(context.session)
        False -> True
      }
      let matches_status = case parsed_status {
        None -> True
        Some(wanted) -> set.status == wanted
      }
      matches_dir && matches_status
    })
  json.array(filtered, types.set_to_json)
}

fn get_set(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  use id <- result.try(rpc.args(
    arguments,
    ["id"],
    decode.field("id", decode.string, decode.success),
    ledger.Invalid("questions.get requires a string id"),
  ))
  use set <- result.try(ledger.get(context.storage, string.trim(id)))
  case
    set.session == context.session
    || set.target_session == Some(context.session)
  {
    True -> Ok(types.set_to_json(set))
    False -> Error(ledger.NotFound)
  }
}

fn answer_set(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use raw_answers <- decode.field("answers", decode.dynamic)
    decode.success(#(id, raw_answers))
  }
  use #(id, raw_answers) <- result.try(rpc.args(
    arguments,
    ["id", "answers"],
    decoder,
    ledger.Invalid("questions.answer requires id and answers dict"),
  ))
  let id = string.trim(id)
  use existing <- result.try(ledger.get(context.storage, id))
  use normalized <- result.try(
    types.normalize_answers(existing.questions, raw_answers)
    |> result.map_error(ledger.Invalid),
  )
  use caller_member <- result.try(
    family.get(context.storage, context.session)
    |> result.map_error(ledger.Storage),
  )
  let caller_name = case caller_member {
    Some(member) -> member.name
    None ->
      case existing.target_name {
        "" -> context.session
        n -> n
      }
  }
  use settled <- result.map(ledger.answer(
    context.storage,
    context.inbox,
    id,
    Some(#(context.session, caller_name)),
    0,
    normalized,
    "",
  ))
  let _notified =
    context.session_state.state(
      command.ExtensionChanged(ledger.session_url(context.session)),
    )
  types.set_to_json(settled)
}

fn dismiss_set(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use reason <- decode.optional_field(
      "reason",
      "",
      decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
    )
    decode.success(#(id, reason))
  }
  use #(id, reason) <- result.try(rpc.args(
    arguments,
    ["id", "reason"],
    decoder,
    ledger.Invalid("questions.dismiss requires id and optional reason"),
  ))
  let id = string.trim(id)
  use existing <- result.try(ledger.get(context.storage, id))
  use caller_member <- result.try(
    family.get(context.storage, context.session)
    |> result.map_error(ledger.Storage),
  )
  let caller_name = case caller_member {
    Some(member) -> member.name
    None ->
      case existing.target_name {
        "" -> context.session
        n -> n
      }
  }
  use settled <- result.map(ledger.dismiss(
    context.storage,
    context.inbox,
    id,
    Some(#(context.session, caller_name)),
    0,
    reason,
    "",
  ))
  let _notified =
    context.session_state.state(
      command.ExtensionChanged(ledger.session_url(context.session)),
    )
  types.set_to_json(settled)
}

fn withdraw_set(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use reason <- decode.optional_field(
      "reason",
      "",
      decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
    )
    decode.success(#(id, reason))
  }
  use #(id, reason) <- result.try(rpc.args(
    arguments,
    ["id", "reason"],
    decoder,
    ledger.Invalid("questions.withdraw requires id and optional reason"),
  ))
  use settled <- result.map(ledger.withdraw(
    context.storage,
    context.inbox,
    context.session,
    string.trim(id),
    reason,
  ))
  let _notified =
    context.session_state.state(
      command.ExtensionChanged(ledger.session_url(context.session)),
    )
  types.set_to_json(settled)
}

fn wait_set(
  context: host.Context,
  arguments: Dynamic,
) -> Result(Json, ledger.Error) {
  use id <- result.try(rpc.args(
    arguments,
    ["id"],
    decode.field("id", decode.string, decode.success),
    ledger.Invalid("questions.wait requires a string id"),
  ))
  use promoted <- result.map(ledger.promote_blocking(
    context.storage,
    context.session,
    string.trim(id),
  ))
  let _notified =
    context.session_state.state(
      command.ExtensionChanged(ledger.session_url(context.session)),
    )
  let _quieted =
    context.session_state.state(command.QuietTurn(turn: None, waits: True))
  types.set_to_json(promoted)
}

fn describe(error: ledger.Error) -> #(String, String) {
  case error {
    ledger.Invalid(message) -> #("invalid", message)
    ledger.NotFound -> #("not_found", "no such question set")
    ledger.Forbidden(message) -> #("forbidden", message)
    ledger.Conflict(message) -> #("conflict", message)
    ledger.Full -> #(
      "full",
      "this session already has "
        <> int.to_string(ledger.max_open_per_session)
        <> " open question sets; wait for or withdraw some first",
    )
    ledger.Storage(message) -> #("storage", message)
  }
}

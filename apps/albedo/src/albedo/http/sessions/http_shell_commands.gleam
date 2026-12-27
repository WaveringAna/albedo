//// Human-only shell resource admission. No request here submits a model turn.

import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/platform/refusal
import albedo/records/commands/shell_commands
import albedo/runtime
import albedo/session
import albedo/session/registry
import albedo_sdk/http_api as sdk_http_api
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/result
import mist

fn envelope(c: shell_commands.Command) -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    200,
    json.object([#("shell_command", shell_commands.encode(c))]),
  )
}

pub fn put(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use command <- result.try(sdk_http_api.body(
      req,
      ["command"],
      decode.field("command", decode.string, decode.success),
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    // Retry reads remain valid before mutable session/workspace checks.
    case shell_commands.read(runtime.ledger(host), id, command_id) {
      Ok(prior) if prior.command == command -> Ok(envelope(prior))
      Ok(_) -> Error(refusal.failure(refusal.ShellCommandConflict))
      Error(refusal.ShellCommandNotFound) -> {
        use _ <- result.try(http_acp.guard(registry, id))
        use worker <- result.try(
          registry.lookup(registry, id) |> result.map_error(refusal.failure),
        )
        session.start_shell_command(worker, command_id, command)
        |> result.map(envelope)
        |> result.map_error(refusal.failure)
      }
      Error(error) -> Error(refusal.failure(error))
    }
  }
  http_api.answer(outcome)
}

pub fn read(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    shell_commands.read(runtime.ledger(host), id, command_id)
    |> result.map(envelope)
    |> result.map_error(refusal.failure)
  }
  http_api.answer(outcome)
}

pub fn stop(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use prior <- result.try(
      shell_commands.read(runtime.ledger(host), id, command_id)
      |> result.map_error(refusal.failure),
    )
    case prior.status {
      shell_commands.Running -> {
        use worker <- result.try(
          registry.lookup(registry, id) |> result.map_error(refusal.failure),
        )
        session.stop_shell_command(worker, command_id)
        |> result.map(envelope)
        |> result.map_error(refusal.failure)
      }
      _ -> Ok(envelope(prior))
    }
  }
  http_api.answer(outcome)
}

pub fn output(
  registry: Subject(registry.Message),
  id: String,
  command_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["offset", "limit"]),
    )
    use offset <- result.try(sdk_http_api.integer_parameter(
      parameters,
      "offset",
      0,
      shell_commands.output_limit,
    ))
    use limit <- result.try(sdk_http_api.integer_parameter(
      parameters,
      "limit",
      4000,
      shell_commands.page_limit,
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use page <- result.try(
      shell_commands.output(runtime.ledger(host), id, command_id, offset, limit)
      |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("text", json.string(page.0)),
        #("next_offset", json.nullable(page.1, json.int)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

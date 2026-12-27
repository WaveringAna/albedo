import albedo_ext_webhooks/generated/request
import albedo_ext_webhooks/ledger as hooks
import albedo_sdk/host
import gleam/bit_array
import gleam/dynamic
import gleam/json
import gleam/result

pub fn handle(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  request.decode(method, args)
  |> result.map_error(hooks.Invalid)
  |> result.try(dispatch(context, _))
  |> result.map_error(describe)
}

fn describe(error: hooks.Error) -> #(String, String) {
  case error {
    hooks.Invalid(message) -> #("invalid", message)
    hooks.Denied -> #("denied", "agent webhook management is disabled")
    hooks.NotFound -> #("not_found", "hook or delivery not found")
    hooks.Conflict -> #("conflict", "hook changed; list and retry")
    hooks.Unauthorized -> #("unauthorized", "invalid signature")
    hooks.Overloaded -> #("overloaded", "inbox full")
    hooks.Gone(..) -> #("moved", "this session moved to another daemon")
    hooks.Storage(message) -> #("storage", message)
  }
}

fn changed(context: host.Context, hook: hooks.Hook) -> Nil {
  context.invalidate(
    [
      "/extensions/webhooks/hooks",
      "/extensions/webhooks/hooks/" <> hook.id <> "?view=configuration",
    ],
    [hook.session],
    False,
  )
}

fn dispatch(
  context: host.Context,
  call: request.Request,
) -> Result(json.Json, hooks.Error) {
  let db = context.storage
  let session = context.session
  let actor = hooks.Agent(session)
  let view = fn(hook) { hooks.to_json(hook, context.intake_port()) }
  let updated = fn(hook) {
    changed(context, hook)
    view(hook)
  }
  case call {
    request.List ->
      hooks.list(db, actor, session) |> result.map(json.array(_, view))
    request.Delivery(id:) ->
      hooks.delivery(db, session, id) |> result.map(delivery)
    request.Create(name:, secret:) ->
      hooks.create(db, actor, session, name, secret)
      |> result.map(provisioned(_, updated))
    request.Rotate(id:, revision:, secret:) ->
      hooks.rotate(db, actor, session, id, revision, secret)
      |> result.map(provisioned(_, updated))
    request.Configure(id:, revision:, header:, prefix:) ->
      hooks.configure(db, actor, session, id, revision, header, prefix)
      |> result.map(updated)
    request.Enable(id:, revision:) ->
      hooks.set_enabled(db, actor, session, id, revision, True)
      |> result.map(updated)
    request.Disable(id:, revision:) ->
      hooks.set_enabled(db, actor, session, id, revision, False)
      |> result.map(updated)
    request.Delete(id:, revision:) ->
      hooks.delete(db, actor, session, id, revision) |> result.map(updated)
  }
}

fn delivery(item: hooks.Delivery) -> json.Json {
  let body = bit_array.to_string(item.body) |> result.unwrap("[binary payload]")
  json.object([
    #("id", json.string(item.id)),
    #("hook", json.string(item.hook)),
    #("name", json.string(item.name)),
    #("body", json.string(body)),
  ])
}

fn provisioned(
  receipt: hooks.Provisioned,
  updated: fn(hooks.Hook) -> json.Json,
) -> json.Json {
  json.object([
    #("hook", updated(receipt.hook)),
    #("secret", json.string(receipt.secret)),
  ])
}

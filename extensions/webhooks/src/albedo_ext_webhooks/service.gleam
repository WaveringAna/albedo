//// Bearer management and raw signed intake share one canonical mount.

import albedo_bytes/digest
import albedo_ext_webhooks/ledger as hooks
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/storage
import albedo_sdk/webhook_address as webhook_intake
import albedo_web/etag
import albedo_wire/common
import albedo_wire/webhooks as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/http.{type Method}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub fn admission(path: List(String), method: Method) -> extension.Admission {
  extension.Admission(
    case api.route("webhooks", method, path) {
      Ok(router.DeliverWebhook(_)) -> extension.SignedBody
      _ -> extension.DaemonToken
    },
    65_536,
  )
}

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  api.dispatch(routes(), daemon, path, req)
}

fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("webhooks", fn(daemon, req, route, matched) {
    case route {
      router.ListHooks -> handle_list_hooks(daemon, matched)
      router.CreateHook -> handle_create_hook(daemon, matched)
      router.GetHook(id) -> handle_get_hook(daemon, id, matched)
      router.PatchHook(id) -> handle_patch_hook(daemon, id, req, matched)
      router.DeleteHook(id) -> handle_delete_hook(daemon, id, req, matched)
      router.RotateHookSecret(id) ->
        handle_rotate_secret(daemon, id, req, matched)
      router.DeliverWebhook(id) -> handle_deliver(daemon, id, req)
      router.ListHookDeliveries(id) ->
        handle_list_deliveries(daemon, id, matched)
      router.GetDelivery(id) -> handle_get_delivery(daemon, id)
      router.GetHookPermission(session) ->
        handle_get_permission(daemon, session)
      router.PatchHookPermission(session) ->
        handle_patch_permission(daemon, session, req, matched)
      _ -> Error(api.not_found())
    }
  })
}

fn failure(error: hooks.Error) -> api.Failure {
  case error {
    hooks.Invalid("name already used" as detail) ->
      api.Failure(409, "name_conflict", detail)
    hooks.Invalid("session webhook limit reached" as detail) ->
      api.Failure(409, "hook_limit", detail)
    hooks.Invalid("webhook body exceeds 64 KiB" as detail) ->
      api.Failure(413, "body_too_large", detail)
    hooks.Invalid(detail) -> api.invalid(detail)
    hooks.NotFound ->
      api.Failure(404, "not_found", "hook, session, or delivery not found")
    hooks.Denied ->
      api.Failure(
        403,
        "permission_denied",
        "agent webhook management is disabled",
      )
    hooks.Conflict ->
      api.Failure(412, "precondition_failed", "webhook configuration changed")
    hooks.Unauthorized ->
      api.Failure(
        403,
        "invalid_signature",
        "missing or invalid webhook signature",
      )
    hooks.Overloaded -> api.Failure(429, "inbox_full", "webhook inbox is full")
    hooks.Gone(..) ->
      api.Failure(410, "session_moved", "this session moved to another daemon")
    hooks.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn handle_list_hooks(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use params.ListHooksQuery(session, limit, next) <- result.try(
    api.decode_query(matched, params.decode_list_hooks_query),
  )
  use _ <- result.try(case session {
    Some(value) -> validate_session(value)
    None -> Ok(Nil)
  })
  let binding = "hooks:" <> option.unwrap(session, "")
  use after <- result.try(page_after(daemon.home, next, binding))
  use found <- result.try(
    hooks.list_page(daemon.storage, session, after, limit + 1)
    |> result.map_error(failure),
  )
  let port = daemon.intake_port()
  let #(items, _) =
    api.bounded_resources(
      list.take(found, limit),
      api.response_limit - 1025,
      1,
      hook_view(_, port),
      wire.encode_hook,
    )
  let next =
    api.next_page_token(
      daemon.home,
      binding,
      list.length(items) < list.length(found),
      list.last(items)
        |> result.map(fn(item) { item.configuration_resource.value.id }),
    )
  Ok(api.reply(200, wire.encode_hook_page(wire.HookPage(items:, next:))))
}

fn validate_session(session: String) -> Result(Nil, api.Failure) {
  use <- bool.guard(
    string.trim(session) == "" || api.scalar_prefix(session, 256) != session,
    Error(api.invalid("session_id must contain 1 to 256 characters")),
  )
  Ok(Nil)
}

fn handle_create_hook(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use fields <- result.try(api.matched_schema(
    matched,
    wire.hook_create_decoder(),
  ))
  use _ <- result.try(validate_session(fields.session_id))
  use provisioned <- result.try(
    hooks.create_configured_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      fields.session_id,
      hooks.Definition(
        fields.name,
        option.unwrap(fields.enabled, True),
        option.unwrap(fields.signature_header, "x-albedo-signature"),
        option.unwrap(fields.signature_prefix, "sha256="),
      ),
      fields.secret,
    )
    |> result.map_error(fn(error) {
      case error {
        hooks.Conflict ->
          api.Failure(
            409,
            "hook_conflict",
            "hook name already exists or session hook limit reached",
          )
        _ -> failure(error)
      }
    }),
  )
  invalidate_hook(daemon.invalidate, provisioned.hook)
  Ok(api.created(
    configuration_url(provisioned.hook.id),
    change(provisioned.hook, Some(provisioned.secret)),
  ))
}

fn handle_get_hook(
  daemon: extension.Daemon,
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let db = daemon.storage
  use #(hook, overview) <- result.try(
    storage.snapshot(db, fn(connection) {
      use hook <- result.try(
        hooks.find_in(connection, id) |> result.map_error(failure),
      )
      use query <- result.try(api.decode_query(
        matched,
        params.decode_get_hook_query,
      ))
      use overview <- result.map(case query.view {
        Some(_) -> Ok(None)
        None ->
          hooks.overview_in(db, connection, hook)
          |> result.map_error(failure)
          |> result.map(Some)
      })
      #(hook, overview)
    }),
  )
  let value = case overview {
    None -> wire.GetHookResponse200HookConfiguration(configuration(hook))
    Some(overview) ->
      wire.GetHookResponse200Hook(hook_view(overview, daemon.intake_port()))
  }
  Ok(api.reply_with_etag(
    200,
    hook_etag(hook),
    wire.encode_get_hook_response200(value),
  ))
}

fn handle_patch_hook(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(api.decode_query(matched, params.decode_patch_hook_query))
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_hook_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, hook_etag(current)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.hook_patch_decoder(),
  ))
  let definition =
    hooks.Definition(
      option.unwrap(fields.name, current.name),
      option.unwrap(fields.enabled, current.enabled),
      option.unwrap(fields.signature_header, current.signature_header),
      option.unwrap(fields.signature_prefix, current.signature_prefix),
    )
  use hook <- result.try(
    hooks.patch(daemon.storage, hooks.Human, current, definition)
    |> result.map_error(failure),
  )
  invalidate_hook(daemon.invalidate, hook)
  Ok(api.reply(200, change(hook, None)))
}

fn handle_delete_hook(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(api.decode_query(matched, params.decode_delete_hook_query))
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_delete_hook_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, hook_etag(current)))
  use hook <- result.try(
    hooks.delete_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      current.session,
      id,
      current.revision,
    )
    |> result.map_error(failure),
  )
  invalidate_hook(daemon.invalidate, hook)
  Ok(api.deletion(id, api.NotRequested))
}

fn handle_rotate_secret(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use current <- result.try(
    hooks.find(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_rotate_hook_secret_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, hook_etag(current)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.hook_secret_request_decoder(),
  ))
  use provisioned <- result.try(
    hooks.rotate_at(
      daemon.storage,
      daemon.home,
      hooks.Human,
      current.session,
      id,
      current.revision,
      fields.secret,
    )
    |> result.map_error(failure),
  )
  invalidate_hook(daemon.invalidate, provisioned.hook)
  Ok(api.reply(200, change(provisioned.hook, Some(provisioned.secret))))
}

fn handle_deliver(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_deliver_webhook_headers,
  ))
  use delivery <- result.try(
    hooks.accept_at(
      daemon.storage,
      daemon.inbox,
      daemon.home,
      id,
      req.headers,
      req.body,
      headers.x_albedo_event_id,
    )
    |> result.map_error(fn(error) {
      case error {
        hooks.Conflict ->
          api.Failure(
            409,
            "event_conflict",
            "event id already used for a different body",
          )
        hooks.Gone(session, name, url, first) -> {
          case first {
            True ->
              daemon.tell_refused(session, "A delivery to webhook " <> name)
            False -> Nil
          }
          case daemon.moved_host(session) {
            Ok(host) ->
              api.Failure(410, "session_moved", moved_detail(host, url))
            Error(reason) -> failure(hooks.Storage(reason))
          }
        }
        _ -> failure(error)
      }
    }),
  )
  let sessions = case hooks.find(daemon.storage, id) {
    Ok(hook) -> [hook.session]
    Error(_) -> []
  }
  daemon.invalidate(
    [
      router.path(router.ListHooks),
      router.path(router.GetHook(id)),
      router.path(router.ListHookDeliveries(id)),
    ],
    sessions,
    False,
  )
  Ok(api.reply(
    202,
    wire.encode_deliver_webhook_response202(wire.DeliverWebhookResponse202(
      delivery,
    )),
  ))
}

fn moved_detail(destination: Option(String), url: Option(String)) -> String {
  let host = option.unwrap(destination, "another daemon")
  case url {
    Some(url) ->
      "this hook's session moved to " <> host <> "; send deliveries to " <> url
    None ->
      "this hook's session moved to "
      <> host
      <> ", which has no url for this hook; ask its owner for one there"
  }
}

fn handle_list_deliveries(
  daemon: extension.Daemon,
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use params.ListHookDeliveriesQuery(state, limit, next) <- result.try(
    api.decode_query(matched, params.decode_list_hook_deliveries_query),
  )
  let binding = "deliveries:" <> id <> ":" <> state
  use after <- result.try(page_after(daemon.home, next, binding))
  use found <- result.try(
    hooks.receipts(daemon.storage, id, state, after, limit + 1)
    |> result.map_error(failure),
  )
  let #(items, _) =
    api.bounded_resources(
      list.take(found, limit),
      api.response_limit - 1025,
      1,
      receipt,
      wire.encode_delivery,
    )
  let next =
    api.next_page_token(
      daemon.home,
      binding,
      list.length(items) < list.length(found),
      list.last(items) |> result.map(fn(item) { item.id }),
    )
  Ok(api.reply(200, wire.encode_delivery_page(wire.DeliveryPage(items:, next:))))
}

fn handle_get_delivery(
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(item, body) <- result.try(
    hooks.receipt(daemon.storage, id) |> result.map_error(failure),
  )
  let payload = case bit_array.to_string(body) {
    Ok(text) ->
      wire.DeliveryDetailPayload(wire.DeliveryDetailPayloadEncodingUtf8, text)
    Error(_) ->
      wire.DeliveryDetailPayload(
        wire.DeliveryDetailPayloadEncodingBase64,
        digest.base64(body),
      )
  }
  let delivery = receipt(item)
  Ok(api.reply(
    200,
    wire.encode_delivery_detail(wire.DeliveryDetail(
      id: delivery.id,
      hook_id: delivery.hook_id,
      session_id: delivery.session_id,
      received_at: delivery.received_at,
      delivered_at: delivery.delivered_at,
      attempts: delivery.attempts,
      deferral_reason: delivery.deferral_reason,
      payload:,
      extra_properties: delivery.extra_properties,
    )),
  ))
}

fn handle_get_permission(
  daemon: extension.Daemon,
  session: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use permission <- result.try(
    hooks.permission(daemon.storage, session) |> result.map_error(failure),
  )
  Ok(api.reply_with_etag(
    200,
    permission_etag(permission),
    wire.encode_hook_permission(permission_value(permission)),
  ))
}

fn handle_patch_permission(
  daemon: extension.Daemon,
  session: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use current <- result.try(
    hooks.permission(daemon.storage, session) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_hook_permission_headers,
  ))
  use _ <- result.try(api.check_match(
    headers.if_match,
    permission_etag(current),
  ))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.hook_permission_patch_decoder(),
  ))
  let enabled = option.unwrap(fields.agent_manage, current.agent_manage)
  use permission <- result.try(
    hooks.patch_permission(daemon.storage, current, enabled)
    |> result.map_error(failure),
  )
  let url = router.path(router.GetHookPermission(session))
  daemon.invalidate([url], [session], False)
  Ok(api.reply(
    200,
    wire.encode_hook_permission_change(wire.HookPermissionChange(
      resource: wire.HookPermissionResource(
        url:,
        etag: permission_etag(permission),
        value: permission_value(permission),
      ),
      notification: api.wire_notification(api.NotRequested),
    )),
  ))
}

fn page_after(
  home: String,
  next: Option(String),
  binding: String,
) -> Result(String, api.Failure) {
  api.page_continuation(home, binding, next)
  |> result.map(option.unwrap(_, ""))
}

fn configuration_url(id: String) -> String {
  router.path(router.GetHook(id)) <> "?view=configuration"
}

fn hook_etag(hook: hooks.Hook) -> String {
  configuration(hook)
  |> wire.encode_hook_configuration
  |> json.to_string
  |> etag.strong
}

fn configuration(hook: hooks.Hook) -> wire.HookConfiguration {
  wire.HookConfiguration(
    id: hook.id,
    session_id: hook.session,
    name: hook.name,
    enabled: hook.enabled,
    signature_header: hook.signature_header,
    signature_prefix: hook.signature_prefix,
    revision: "hook-revision-" <> int.to_string(hook.revision),
  )
}

fn resource(hook: hooks.Hook) -> wire.HookConfigurationResource {
  wire.HookConfigurationResource(
    configuration_url(hook.id),
    hook_etag(hook),
    configuration(hook),
  )
}

fn hook_view(overview: hooks.Overview, port: Result(Int, Nil)) -> wire.Hook {
  wire.Hook(
    configuration_resource: resource(overview.hook),
    delivery_url: option.map(
      option.from_result(port),
      webhook_intake.delivery_url(_, overview.hook.id),
    ),
    pending_count: overview.pending,
    deferral_reason: option.map(overview.deferral, deferral),
  )
}

fn change(hook: hooks.Hook, secret: Option(String)) -> json.Json {
  wire.encode_hook_change(wire.HookChange(
    resource: resource(hook),
    notification: api.wire_notification(api.NotRequested),
    secret:,
  ))
}

pub fn invalidate_hook(
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  hook: hooks.Hook,
) -> Nil {
  invalidate(
    [router.path(router.ListHooks), configuration_url(hook.id)],
    [hook.session],
    False,
  )
}

fn permission_value(permission: hooks.Permission) -> wire.HookPermission {
  wire.HookPermission(
    session_id: permission.session,
    agent_manage: permission.agent_manage,
    revision: "hook-permission-" <> int.to_string(permission.revision),
  )
}

fn permission_etag(permission: hooks.Permission) -> String {
  permission_value(permission)
  |> wire.encode_hook_permission
  |> json.to_string
  |> etag.strong
}

fn deferral(detail: String) -> common.SafeReason {
  common.SafeReason("delivery_deferred", api.scalar_prefix(detail, 4096))
}

fn receipt(item: hooks.Receipt) -> wire.Delivery {
  wire.Delivery(
    id: item.id,
    hook_id: item.hook,
    session_id: item.session,
    received_at: item.received_at,
    delivered_at: item.delivered_at,
    attempts: item.attempts,
    deferral_reason: option.map(item.deferral, deferral),
    extra_properties: dict.new(),
  )
}

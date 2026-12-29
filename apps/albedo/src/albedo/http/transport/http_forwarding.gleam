//// Routes a daemon serves to the one its sessions moved from, through that
//// daemon's relay: letters pushed here, the long-poll that collects letters
//// for it, and the relatives it left behind (`transfer/forwarding.gleam`).

import albedo/http/http_api
import albedo/platform/refusal
import albedo/records/transfer/forwarding
import albedo/runtime
import albedo/session/registry
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/settings
import albedo_sdk/store
import albedo_wire/transfers as wire
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/result
import mist

// A 1 MiB body can expand sixfold when its control bytes are JSON escaped.
pub const body_limit = 7_340_032

fn ledger(
  registry: Subject(registry.Message),
) -> Result(store.Store, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(runtime.ledger)
  |> result.map_error(refusal.failure)
}

/// `POST /mail/forwarded`: pushed letters, each admitted once by its id.
pub fn admit(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.admit_forwarded_mail_request_decoder(),
    ))
    use db <- result.try(ledger(registry))
    let source =
      request.get_header(req, "x-albedo-mesh-peer") |> result.unwrap("")
    let acks = forwarding.pushed(db, settings.home(), source, body)
    Ok(sdk_http_api.reply(
      200,
      wire.encode_admit_forwarded_mail_response200(
        wire.AdmitForwardedMailResponse200(acks:),
      ),
    ))
  })
}

/// `POST /mail/forwarded/collect`: settles what the caller admitted, then
/// answers the letters waiting for it, held until one is or `wait_ms` ends.
pub fn collect(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use body <- result.try(sdk_http_api.schema_body(
      req,
      forwarding.with_legacy_acks(wire.collect_forwarded_mail_request_decoder()),
    ))
    use db <- result.try(ledger(registry))
    forwarding.collect(db, body.origin, body.host, body.acks, body.wait_ms)
    |> result.map(fn(letters) {
      sdk_http_api.reply(
        200,
        wire.encode_collect_forwarded_mail_response200(
          wire.CollectForwardedMailResponse200(letters:),
        ),
      )
    })
    |> result.map_error(fn(reason) {
      refusal.failure(refusal.StorageFailed(reason))
    })
  })
}

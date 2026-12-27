//// Routes a daemon serves to the one its sessions moved from, through that
//// daemon's relay: letters pushed here, the long-poll that collects letters
//// for it, and the relatives it left behind (`transfer/forwarding.gleam`).

import albedo/http/http_api
import albedo/platform/refusal
import albedo/records/transfer/forwarding
import albedo/runtime
import albedo/session/registry
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/result
import mist

fn ledger(
  registry: Subject(registry.Message),
) -> Result(store.Store, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(runtime.ledger)
  |> result.map_error(refusal.failure)
}

/// `POST /mail/forwarded`: letters from a daemon this one's sessions moved
/// from, each admitted once by its id.
pub fn admit(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use #(origin, host, letters) <- result.try(
      sdk_http_api.body(req, ["origin", "host", "letters"], {
        use origin <- decode.field("origin", decode.string)
        use host <- decode.field("host", decode.string)
        use letters <- decode.field(
          "letters",
          decode.list(forwarding.wire_decoder()),
        )
        decode.success(#(origin, host, letters))
      }),
    )
    use db <- result.try(ledger(registry))
    let acks = forwarding.admit(db, origin, host, letters)
    Ok(sdk_http_api.reply(
      200,
      json.object([#("acks", json.array(acks, forwarding.ack_json))]),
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
    use #(origin, host, acks, wait) <- result.try(
      sdk_http_api.body(req, ["origin", "host", "acks", "wait_ms"], {
        use origin <- decode.field("origin", decode.string)
        use host <- decode.field("host", decode.string)
        use acks <- decode.field("acks", decode.list(forwarding.ack_decoder()))
        use wait <- decode.field("wait_ms", decode.int)
        decode.success(#(origin, host, acks, wait))
      }),
    )
    use db <- result.try(ledger(registry))
    forwarding.collect(db, origin, host, acks, wait)
    |> result.map(fn(letters) {
      sdk_http_api.reply(
        200,
        json.object([#("letters", forwarding.wires_json(letters))]),
      )
    })
    |> result.map_error(fn(reason) {
      refusal.failure(refusal.StorageFailed(reason))
    })
  })
}

//// Shared HTTP handling for extension services.

import albedo_sdk/extension
import albedo_sdk/http_api
import gleam/http/request
import gleam/http/response
import gleam/result
import mist

/// A buffered JSON service authenticated with the daemon token. Ingress
/// enforces `body_limit` before calling the handler. The handler owns routes,
/// query and body decoding, and domain errors; this adapter renders failures.
/// Streaming and signed-body services use `extension.Service` directly.
pub fn json(
  body_limit: Int,
  handle: fn(extension.Daemon, List(String), request.Request(BitArray)) ->
    Result(response.Response(mist.ResponseData), http_api.Failure),
) -> extension.Service {
  extension.Service(
    admission: fn(_, _) {
      extension.Admission(extension.DaemonToken, body_limit)
    },
    handle: fn(daemon, path, req, _live) {
      let outcome = {
        use _ <- result.try(http_api.accepts_json(req))
        handle(daemon, path, req)
      }
      case outcome {
        Ok(reply) -> reply
        Error(failure) -> http_api.fail(failure)
      }
    },
  )
}

/// A buffered service authenticated with the daemon token and dispatched
/// by generated OpenAPI route.
pub fn routes(
  body_limit: Int,
  routes: http_api.Routes(extension.Daemon),
) -> extension.Service {
  extension.Service(
    admission: fn(_, _) {
      extension.Admission(extension.DaemonToken, body_limit)
    },
    handle: fn(daemon, path, req, _live) {
      http_api.dispatch(routes, daemon, path, req)
    },
  )
}

//// Observe the response returned to Mist, not delivery to the client.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import gleam/http/response.{type Response}

pub fn observe(handle: fn() -> Response(a)) -> Response(a) {
  let reply = metrics.time(metric.HttpResponse, handle)
  metrics.count(case reply.status / 100 {
    1 -> metric.HttpInformational
    2 -> metric.HttpSuccess
    3 -> metric.HttpRedirect
    4 -> metric.HttpClientError
    5 -> metric.HttpServerError
    _ -> metric.HttpOther
  })
  reply
}

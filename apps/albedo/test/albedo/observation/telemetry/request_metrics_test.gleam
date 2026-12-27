//// A status classifier alone cannot catch a dropped error response, a
//// fabricated sample on panic or a response changed by the wrapper.

import albedo/http/request_metrics
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import albedo_property
import albedo_protect
import gleam/http/response
import gleam/list
import qcheck

pub fn only_returned_responses_are_timed_and_counted_by_status_class_test() -> Nil {
  use registry <- metrics_fixture.record()
  let assert Error(_) =
    albedo_protect.rescue(fn() {
      use <- request_metrics.observe()
      panic as "request failed before returning a response"
    })
  assert metrics_fixture.samples(registry, metric.HttpResponse) == 0
  assert metrics_fixture.value(registry, metric.HttpServerError) == 0

  use suffix <- albedo_property.run(4, qcheck.bounded_int(0, 99))
  let classes = [
    #(0, metric.HttpOther),
    #(100, metric.HttpInformational),
    #(200, metric.HttpSuccess),
    #(300, metric.HttpRedirect),
    #(400, metric.HttpClientError),
    #(500, metric.HttpServerError),
    #(600, metric.HttpOther),
  ]
  let samples = metrics_fixture.samples(registry, metric.HttpResponse)
  list.each(classes, fn(entry) {
    let #(base, counter) = entry
    let before = metrics_fixture.value(registry, counter)
    let reply = response.new(base + suffix) |> response.set_body("body")
    assert request_metrics.observe(fn() { reply }) == reply
    assert metrics_fixture.value(registry, counter) == before + 1
  })
  assert metrics_fixture.samples(registry, metric.HttpResponse)
    == samples + list.length(classes)
}

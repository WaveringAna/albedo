//// An estimate is the provider's own count of what it has seen, carried to
//// what it has not: it starts high, follows the reports, and stays apart
//// from what was measured.

import albedo_model as types
import albedo_model/size
import albedo_openai
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn route(name: String) -> size.Route {
  size.Route("https://example.test/" <> name, "model-" <> name, size.by_bytes)
}

fn request(bytes: Int) -> types.Request {
  albedo_openai.request("model", [types.User(string.repeat("x", bytes))])
}

pub fn a_route_without_reports_prices_high_test() -> Nil {
  let fresh = route(int.to_string(int.random(1_000_000_000)))
  let assert size.Provisional(per_mille, 0) = size.correction(fresh)
  assert per_mille > 1000
  let assert size.Estimated(tokens, _) =
    size.estimate(fresh, [types.User(string.repeat("x", 4000))])
  assert tokens > 1000
}

pub fn reports_settle_the_correction_on_the_provider_ratio_test() -> Nil {
  let learning = route(int.to_string(int.random(1_000_000_000)))
  // The provider counts twice what the crude measure says, every time.
  list.each([1, 2, 3, 4, 5, 6, 7, 8], fn(_) {
    let sent = request(40_000)
    let assert size.Estimated(crude, _) =
      size.estimate_request(
        size.Route("crude", "crude", size.by_bytes),
        "",
        [],
        sent.input,
      )
    // A route with no reports estimates at its prior; undo it to get the
    // crude count the provider ratio is taken against.
    size.observe(learning, crude * 1000 / 1500 * 2, sent)
  })
  let assert size.Calibrated(per_mille) = size.correction(learning)
  assert per_mille > 1800 && per_mille < 2200
}

pub fn a_total_keeps_measured_and_estimated_apart_test() -> Nil {
  let correction = size.Calibrated(1200)
  let total =
    size.total([
      size.Measured(100, size.ReportedUsage),
      size.Estimated(30, correction),
      size.Measured(5, size.CountEndpoint),
    ])
  assert total == size.Total(105, True, 30, Some(correction))
  assert size.total_tokens(total) == 135
  assert size.total([]) == size.Total(0, False, 0, None)
}

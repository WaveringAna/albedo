//// When a stored account's recorded limits end, by meter. A mark Google or a
//// provider did not attribute to a meter limits the whole account, so a
//// metered lookup that misses it offers a limited account to the next request.

import albedo_sdk/accounts
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

pub fn an_account_wide_mark_limits_every_meter_beside_meter_marks_test() -> Nil {
  let account =
    parse("{\"limitedUntil\":5000,\"limitedMeters\":{\"claude\":3000}}")
  assert accounts.until_of(account, Some("gemini")) == 5000
  assert accounts.until_of(account, Some("claude")) == 5000
  assert accounts.until_of(account, None) == 5000
}

pub fn a_meter_mark_outlasting_the_account_wide_one_wins_test() -> Nil {
  let account =
    parse("{\"limitedUntil\":2000,\"limitedMeters\":{\"claude\":3000}}")
  assert accounts.until_of(account, Some("claude")) == 3000
  assert accounts.until_of(account, Some("gemini")) == 2000
  assert accounts.until_of(
      parse("{\"limitedMeters\":{\"claude\":3000}}"),
      Some("gemini"),
    )
    == 0
}

fn parse(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

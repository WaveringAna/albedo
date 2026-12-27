//// A kernel started before notice keys outlives a daemon upgrade and still
//// posts, withdraws and asks in the older shape: its notices must not be lost.

import albedo_sdk/input
import albedo_sdk/notice
import gleam/json
import gleeunit/should

pub fn a_notice_keeps_its_key_test() -> Nil {
  let assert Ok(posted) =
    json.parse(
      "{\"key\":\"k1\",\"display\":\"d\",\"text\":\"t\"}",
      notice.posted_decoder("session", "job"),
    )
  posted.key |> should.equal(input.Once("k1"))
}

pub fn a_notice_without_a_key_gets_one_test() -> Nil {
  let assert Ok(posted) =
    json.parse(
      "{\"display\":\"d\",\"text\":\"t\"}",
      notice.posted_decoder("session", "job"),
    )
  let assert input.Once(key) = posted.key
  { key != "" } |> should.be_true
}

pub fn withdrawal_takes_keys_or_the_older_ids_test() -> Nil {
  json.parse("{\"keys\":[\"a\"]}", notice.keys_decoder())
  |> should.equal(Ok(["a"]))
  json.parse("{\"ids\":[\"b\"]}", notice.keys_decoder())
  |> should.equal(Ok(["b"]))
}

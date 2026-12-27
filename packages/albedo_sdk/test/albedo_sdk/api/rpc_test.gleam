//// Catch argument and host envelope corruption at the SDK boundary, where
//// we can also count dispatches without a live kernel or extension.

import albedo_property
import albedo_sdk/rpc
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn args_reject_unknown_fields_test() -> Nil {
  use suffix <- albedo_property.run(40, qcheck.string())
  let decoder = decode.field("known", decode.int, decode.success)
  let assert Ok(valid) = json.parse("{\"known\":1}", decode.dynamic)
  let assert Ok(invalid) =
    json.object([#("known", json.int(1)), #("extra" <> suffix, json.null())])
    |> json.to_string
    |> json.parse(decode.dynamic)
  assert rpc.args(valid, ["known"], decoder, "invalid") == Ok(1)
  assert rpc.args(invalid, ["known"], decoder, "invalid") == Error("invalid")
}

pub fn reply_keeps_error_messages_and_normalizes_plugin_codes_test() -> Nil {
  use message <- albedo_property.run(40, qcheck.string())
  let decoder = {
    use ok <- decode.field("ok", decode.bool)
    use code <- decode.field("code", decode.string)
    use message <- decode.field("message", decode.string)
    decode.success(#(ok, code, message))
  }
  let encoded = rpc.reply(Error(#("extension_specific", message)))
  assert json.parse(encoded, decoder) == Ok(#(False, "failed", message))
}

pub fn near_limit_observations_leave_the_answer_unchanged_test() -> Nil {
  let body = string.repeat("x", 8_388_608 - 48)
  let answer = Ok(json.string(body))
  let encoded =
    rpc.observed_reply(fn(_) { Some(json.string("optional timing")) }, fn() {
      answer
    })
  assert encoded == rpc.reply(answer)
}

pub fn observing_once_preserves_the_route_result_even_on_crash_test() -> Nil {
  use #(ok, text) <- albedo_property.run(
    40,
    qcheck.tuple2(qcheck.bool(), qcheck.string()),
  )
  let quoted = json.to_string(json.string(text))
  let #(answer, fields) = case ok {
    True -> #(
      Ok(json.object([#("delivery_v1", json.string(text))])),
      "\"ok\":true,\"value\":{\"delivery_v1\":" <> quoted <> "}",
    )
    False -> #(
      Error(#("timeout", text)),
      "\"ok\":false,\"code\":\"timeout\",\"message\":" <> quoted,
    )
  }
  let plain = "{" <> fields <> "}"
  assert rpc.reply(answer) == plain
  let call = fn(observe) {
    let events = process.new_subject()
    let encoded =
      rpc.observed_reply(
        fn(success) {
          process.send(events, Some(success))
          observe()
        },
        fn() {
          process.send(events, None)
          answer
        },
      )
    assert process.receive(events, 0) == Ok(None)
    assert process.receive(events, 0) == Ok(Some(ok))
    assert process.receive(events, 0) == Error(Nil)
    encoded
  }
  assert call(fn() { None }) == plain
  assert call(fn() { panic as "observer failed" }) == plain
  let observed = call(fn() { Some(json.object([#("count", json.int(1))])) })
  let assert Ok(expected) =
    json.parse(
      "{" <> fields <> ",\"delivery_v1\":{\"count\":1}}",
      decode.dynamic,
    )
  assert json.parse(observed, decode.dynamic) == Ok(expected)
}

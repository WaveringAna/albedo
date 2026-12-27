import albedo_property
import albedo_sdk/rpc
import gleam/dynamic/decode
import gleam/json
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

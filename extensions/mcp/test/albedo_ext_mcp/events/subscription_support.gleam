//// The stdio fake the subscription tests drive: its transport, what it has
//// received, and the frames a test has it write.

import albedo_ext_mcp/client
import albedo_file
import albedo_ports/subprocess
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/result

/// The longest wait for a step a test expects.
pub const wait_ms = 20_000

/// The fake's transport. `mode` is "modern" for a 2026-07-28 server and
/// "legacy" for one opened by initialize; `capabilities` is what it
/// declares.
pub fn transport(mode: String, capabilities: Json) -> client.Transport {
  fake(mode, capabilities, [])
}

/// The transport of a fake that never acknowledges a listen request.
pub fn unacknowledging(mode: String, capabilities: Json) -> client.Transport {
  fake(mode, capabilities, [#("SUBSCRIPTION_ACKNOWLEDGE", "never")])
}

fn fake(
  mode: String,
  capabilities: Json,
  settings: List(#(String, String)),
) -> client.Transport {
  let environment =
    subprocess.exact_environment(
      [
        #("SUBSCRIPTION_MODE", mode),
        #("SUBSCRIPTION_CAPABILITIES", json.to_string(capabilities)),
        ..settings
      ],
      ["PATH"],
    )
  let python = subprocess.on_path("python3") |> result.unwrap("python3")
  client.Stdio(python, [script()], environment)
}

/// The script, from the package root `gleam test` runs in, else from the
/// repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/subscription_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/subscription_server.py",
  ]
  list.find(candidates, albedo_file.is_regular)
  |> result.unwrap("test/albedo_ext_mcp/subscription_server.py")
}

/// Has the fake write `frames` once it has answered.
pub fn push(connection: client.Client, frames: List(Json)) -> Nil {
  let params =
    json.object([#("frames", json.preprocessed_array(frames))])
    |> json.to_string
  let assert Ok(_) = client.request(connection, "test/push", params, wait_ms)
  Nil
}

/// Every message the fake has received with `method`, oldest first.
pub fn received(connection: client.Client, method: String) -> List(Dynamic) {
  let assert Ok(answer) = client.request(connection, "test/seen", "{}", wait_ms)
  let assert Ok(seen) =
    decode.run(answer, decode.at(["seen"], decode.list(decode.dynamic)))
  list.filter(seen, fn(message) {
    decode.run(message, decode.at(["method"], decode.string)) == Ok(method)
  })
}

/// One notification frame of `method` with `params`, on the subscription
/// `subscription` names: "$N" for the fake's Nth listen request, or another
/// id as it is.
pub fn notification(
  method: String,
  subscription: Json,
  params: List(#(String, Json)),
) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string(method)),
    #(
      "params",
      json.object([
        #(
          "_meta",
          json.object([
            #("io.modelcontextprotocol/subscriptionId", subscription),
          ]),
        ),
        ..params
      ]),
    ),
  ])
}

/// The response that closes the fake's Nth listen request gracefully.
pub fn closed(listen: Int) -> Json {
  let id = json.string("$" <> int.to_string(listen))
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", id),
    #(
      "result",
      json.object([
        #("resultType", json.string("complete")),
        #(
          "_meta",
          json.object([#("io.modelcontextprotocol/subscriptionId", id)]),
        ),
      ]),
    ),
  ])
}

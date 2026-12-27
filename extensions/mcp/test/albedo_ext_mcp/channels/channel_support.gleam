//// The stdio fake the channel tests drive: its transport, the notification
//// frames a test pushes, and the push itself.

import albedo_ext_mcp/client
import albedo_file
import albedo_ports/subprocess
import gleam/json.{type Json}
import gleam/list
import gleam/result

/// The longest wait for a step a test expects.
pub const wait_ms = 20_000

/// The fake server's transport. `mode` is "modern" for a 2026-07-28 server
/// and "legacy" for one opened by initialize; `declared` says whether it
/// declares the channel capability.
pub fn transport(mode: String, declared: Bool) -> client.Transport {
  let capability = case declared {
    True -> "1"
    False -> "0"
  }
  let environment =
    subprocess.exact_environment(
      [#("CHANNEL_MODE", mode), #("CHANNEL_CAPABILITY", capability)],
      ["PATH"],
    )
  let python = subprocess.on_path("python3") |> result.unwrap("python3")
  client.Stdio(python, [script()], environment)
}

/// The script, from the package root `gleam test` runs in, else from the
/// repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/channel_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/channel_server.py",
  ]
  list.find(candidates, albedo_file.is_regular)
  |> result.unwrap("test/albedo_ext_mcp/channel_server.py")
}

/// One `notifications/claude/channel` frame carrying `content` and `meta`.
pub fn notification(content: String, meta: List(#(String, String))) -> Json {
  frame(
    "notifications/claude/channel",
    Ok(
      json.object([
        #("content", json.string(content)),
        #(
          "meta",
          json.object(
            list.map(meta, fn(pair) { #(pair.0, json.string(pair.1)) }),
          ),
        ),
      ]),
    ),
  )
}

/// One notification frame of `method`, with `params` when given.
pub fn frame(method: String, params: Result(Json, Nil)) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string(method)),
    ..case params {
      Ok(params) -> [#("params", params)]
      Error(Nil) -> []
    }
  ])
}

/// Has the fake write `early` before it answers and `frames` after.
pub fn push(
  connection: client.Client,
  early early: List(Json),
  frames frames: List(Json),
) -> Nil {
  let params =
    json.object([
      #("early", json.preprocessed_array(early)),
      #("frames", json.preprocessed_array(frames)),
    ])
    |> json.to_string
  let assert Ok(_) = client.request(connection, "test/push", params, wait_ms)
  Nil
}

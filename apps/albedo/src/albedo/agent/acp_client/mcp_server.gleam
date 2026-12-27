//// The MCP server an agent reaches albedo's python tool through. It lists
//// one tool and runs its calls for the turn that serves the conversation
//// (`bridge`). This module answers one JSON-RPC message; the HTTP route
//// that carries it is `http/http_agent_mcp`.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/prompt
import albedo/kernel/commands/python_tool
import albedo_json
import albedo_model as types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/string_tree

/// The newest MCP revision this server was written against. A client that
/// names another gets its own back, since the three methods served here did
/// not change between revisions.
const revision = "2025-06-18"

const parse_error = -32_700

/// What to send back for one message.
pub type Reply {
  /// A JSON body, with status 200.
  Body(String)
  /// Nothing: the message was a notification. Status 202.
  Accepted
}

/// Answers the JSON-RPC message in `body` for the conversation `token`
/// names.
pub fn answer(token: String, body: String) -> Reply {
  case jsonrpc.decode(body) {
    Error(Nil) ->
      Body(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":"
        <> json.to_string(json.int(parse_error))
        <> ",\"message\":\"not a JSON-RPC message\"}}",
      )
    Ok(jsonrpc.Notification(..)) | Ok(jsonrpc.Response(..)) -> Accepted
    Ok(jsonrpc.Request(id, method, params)) ->
      Body(
        string_tree.to_string(case served(token, method, params) {
          Ok(result) -> jsonrpc.result(id, result)
          Error(refusal) -> jsonrpc.error(id, refusal.0, refusal.1)
        }),
      )
  }
}

fn served(
  token: String,
  method: String,
  params: Dynamic,
) -> Result(Json, #(Int, String)) {
  case method {
    "initialize" ->
      Ok(
        json.object([
          #(
            "protocolVersion",
            json.string(
              decode.run(params, decode.at(["protocolVersion"], decode.string))
              |> unwrap(revision),
            ),
          ),
          #("capabilities", json.object([#("tools", json.object([]))])),
          #(
            "serverInfo",
            json.object([
              #("name", json.string("albedo")),
              #("version", json.string("1")),
            ]),
          ),
        ]),
      )
    "ping" -> Ok(json.object([]))
    "tools/list" -> Ok(json.object([#("tools", json.array([tool()], listed))]))
    "tools/call" -> called(token, params)
    _ -> Error(#(jsonrpc.method_not_found, "albedo does not serve " <> method))
  }
}

fn tool() -> types.Tool {
  python_tool.tool().definition
}

fn listed(tool: types.Tool) -> Json {
  json.object([
    #("name", json.string(tool.name)),
    #("description", json.string(tool.description)),
    #("inputSchema", tool.parameters),
  ])
}

fn called(token: String, params: Dynamic) -> Result(Json, #(Int, String)) {
  let named = decode.run(params, decode.at(["name"], decode.string))
  let arguments =
    decode.run(params, decode.at(["arguments"], decode.dynamic))
    |> unwrap(dynamic.properties([]))
  case named == Ok(tool().name) {
    False -> Error(#(-32_602, "albedo serves one tool, " <> tool().name))
    True ->
      Ok(case bridge.python(token, albedo_json.encode(arguments)) {
        bridge.Answered(bridge.Served(text, images)) ->
          content([said(text), ..list.map(images, shown)], False)
        bridge.NoTurn ->
          content(
            [
              said(
                "No albedo turn is running for this conversation, so the call did not run.",
              ),
            ],
            True,
          )
        bridge.Failed(why) -> content([said(why)], True)
      })
  }
}

fn content(blocks: List(Json), failed: Bool) -> Json {
  json.object([
    #("content", json.preprocessed_array(blocks)),
    #("isError", json.bool(failed)),
  ])
}

fn said(text: String) -> Json {
  json.object([#("type", json.string("text")), #("text", json.string(text))])
}

fn shown(image: types.Image) -> Json {
  let mime_type = types.image_meta(image).0
  case prompt.payload(image) {
    Ok(data) ->
      json.object([
        #("type", json.string("image")),
        #("data", json.string(data)),
        #("mimeType", json.string(mime_type)),
      ])
    Error(Nil) ->
      said("(a picture that could not be read: " <> mime_type <> ")")
  }
}

fn unwrap(read: Result(a, List(decode.DecodeError)), otherwise: a) -> a {
  case read {
    Ok(value) -> value
    Error(_) -> otherwise
  }
}
